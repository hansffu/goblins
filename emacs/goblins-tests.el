;;; goblins-tests.el --- Goblins frontend tests -*- lexical-binding: t; no-byte-compile: t; -*-

(require 'ert)
(require 'goblins)
(require 'goblins-workspace)
(require 'goblins-views)
(require 'goblins-raids)
(require 'goblins-terminal)
(require 'goblins-acp-tests)

(ert-deftest goblins-initialize-contract-fixture ()
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :null-object nil)))
         (host (plist-get fixtures :host_initialize)))
    (should (goblins--initialize-valid-p host))
    (should (goblins--initialize-valid-p
             (plist-get (plist-get fixtures :forward_compatibility) :host_initialize)))
    (should-not (goblins--initialize-valid-p (plist-get fixtures :sandbox_initialize)))
    (dolist (key '(:api :role :instance :features :configuration :limits))
      (let ((broken (copy-tree host)))
        (cl-remf broken key)
        (should-not (goblins--initialize-valid-p broken))))
    (let ((broken (copy-tree host)))
      (setf (plist-get broken :features) [1])
      (should-not (goblins--initialize-valid-p broken)))))

(ert-deftest goblins-session-contract-fixtures ()
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :null-object nil))))
    ;; A runtime without Linux namespaces reports a null identity.
    (dolist (record (list (plist-get fixtures :host_session)
                          (plist-put (copy-sequence (plist-get fixtures :host_session))
                                     :identity nil)))
      (with-temp-buffer
        (goblins--insert-agent-fields record)
        (should (string-match-p "Session:.*session-id" (buffer-string)))
        (should (string-match-p "State:.*running" (buffer-string)))
        (should (string-match-p "Activity:.*working" (buffer-string)))))
    (should (equal (plist-get (goblins--session-worktree
                              (plist-get fixtures :host_session)) :path)
                   "/host/worktrees/branch"))))

;; Unit tests check failure notices; reconnection has tests of its own.
(setq goblins-reconnect-delays nil)

(defvar goblins-test--cli-answers nil
  "Alist of client arguments to (OK . OUTPUT) for `goblins--dashboard-cli'
in unit tests, which run no client; others fail.")

(defun goblins-test--dashboard-cli (arguments callback)
  (let ((answer (cdr (assoc arguments goblins-test--cli-answers))))
    (funcall callback (car answer) (or (cdr answer) "no client in unit tests"))))

;; Live tests name the client under test; unit tests run none.
(unless (getenv "GOBLINS_APP")
  (advice-add 'goblins--dashboard-cli :override #'goblins-test--dashboard-cli))
(require 'project)
(defvar ghostel-identity)
(defvar ghostel-query-before-killing)
(defvar ghostel--process)

(defun goblins-test--request (id &optional state)
  (list :id id :session "session-a" :approval (concat "approval-" id)
        :agent_name "snikk" :package "hello" :reason "Try a live grant 🐟"
        :state (or state "pending")))

(defun goblins-test--snapshot (&rest requests)
  (list :instance "daemon-a"
        :sessions [(:id "session-a" :agent_name "snikk" :name "shell"
                    :state "running" :initial_packages ["fish"] :packages [])]
        :permissions (vconcat requests)))

(defmacro goblins-test--buffer (&rest body)
  (declare (indent 0))
  `(with-temp-buffer
     (goblins-status-mode)
     (setq goblins--directory "/tmp/goblins-test"
           goblins--instance "daemon-a"
           goblins--subscription "subscription-a"
           goblins--sequence 1
           goblins--snapshot (goblins-test--snapshot (goblins-test--request "a"))
           goblins--decisions (make-hash-table :test #'equal))
     (goblins--render)
     ,@body))

(defun goblins-test--goto (id)
  (goto-char (point-min))
  (let (found)
    (while (and (not found) (< (point) (point-max)))
      (let ((s (magit-current-section)))
        (when (and (object-of-class-p s 'goblins-request-section)
                   (equal (oref s value) id))
          (setq found t)))
      (unless found (forward-line 1)))
    (should found)))

(ert-deftest goblins-details-are-separate-from-section-folding ()
  (goblins-test--buffer
    (should buffer-read-only)
    (should (string-match-p "snikk +— +shell +running" (buffer-string)))
    (should-not (string-match-p "Session:\\|Startup:\\|Reason:\\|Goblins details" (buffer-string)))
    (goblins-test--goto-agent "session-a")
    (call-interactively (key-binding (kbd "TAB")))
    (should-not (string-match-p "Session:" (buffer-string)))
    (call-interactively (key-binding (kbd "=")))
    (should goblins--details)
    (should (string-match-p "Session:.*session-a" (buffer-string)))
    (should (string-match-p "Startup:.*fish" (buffer-string)))
    (should-not (string-match-p "Needs you" (buffer-string)))
    (let ((text (buffer-string)))
      (call-interactively (key-binding (kbd "TAB")))
      (should (equal text (buffer-string))))
    (goblins-quit)
    (should-not goblins--details)
    (should (equal (oref (magit-current-section) value) "session-a"))
    (should-not (string-match-p "Session:" (buffer-string)))
    (goblins-test--goto "a")
    (call-interactively (key-binding (kbd "TAB")))
    (should-not (string-match-p "Try a live grant" (buffer-string)))
    (call-interactively (key-binding (kbd "RET")))
    (should (string-match-p "Try a live grant 🐟" (buffer-string)))
    (should (equal (oref (magit-current-section) value) "a"))
    (goblins-back)
    (should (equal (oref (magit-current-section) value) "a"))
    (should-not (string-match-p "Try a live grant" (buffer-string)))))

(ert-deftest goblins-permission-decision-contract-fixture ()
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :false-object :json-false :null-object nil)))
         (params (plist-get fixtures :permission_decision)))
    (dolist (approved '(nil t))
      (goblins-test--buffer
        (let ((goblins--connection 'test) sent)
          (cl-letf (((symbol-function 'goblins--request)
                     (lambda (method request callback)
                       (setq sent (list method request))
                       ;; The historical callback ignores successful bodies.
                       (funcall callback [legacy]))))
            (goblins--decide-record (goblins-test--request "a") approved))
          (let ((expected (copy-sequence params)))
            (setf (plist-get expected :approved) (if approved t :json-false))
            (should (equal sent (list 'permissions.decide expected)))))))))

;; Only an approved port request carries another host side.
(ert-deftest goblins-port-approval-sends-the-host-side ()
  (dolist (case '(("port" t "9000" "9000")
                  ("port" t nil nil)
                  ("port" nil "9000" nil)
                  ("package" t "9000" nil)))
    (goblins-test--buffer
      (let ((goblins--connection 'test)
            (record (plist-put (copy-sequence (goblins-test--request "a")) :kind (nth 0 case)))
            sent)
        (cl-letf (((symbol-function 'goblins--request)
                   (lambda (method request callback)
                     (setq sent (list method request))
                     (funcall callback nil))))
          (goblins--decide-record record (nth 1 case) nil (nth 2 case)))
        (should (equal (plist-get (nth 1 sent) :port) (nth 3 case)))
        (unless (nth 3 case)
          (should-not (plist-member (nth 1 sent) :port)))))))

(ert-deftest goblins-live-details-and-approval-use-the-displayed-identity ()
  (goblins-test--buffer
    (goblins-test--goto-agent "session-a")
    (goblins-details)
    (plist-put (aref (plist-get goblins--snapshot :sessions) 0) :packages ["cowsay"])
    (goblins--render)
    (should (string-match-p "Granted:.*cowsay" (buffer-string)))
    (goblins-back)
    (goblins-test--goto "a")
    (goblins-details)
    (search-forward "Reason:")
    (let ((goblins--connection 'test) sent)
      (cl-letf (((symbol-function 'goblins--request)
                 (lambda (method params _callback) (setq sent (list method params)))))
        (goblins-deny))
      (should (equal sent '(permissions.decide
                            (:session "session-a" :request "a" :approval "approval-a"
                             :approved :json-false)))))))

(ert-deftest goblins-docker-approval-shows-authority-description ()
  (goblins-test--buffer
    (let ((request (goblins-test--request "docker")))
      (setq request (plist-put request :kind "docker")
            request (plist-put request :package "Docker engine")
            request (plist-put request :preview '(:description "Private engine; delete data on exit"))
            goblins--snapshot (goblins-test--snapshot request)))
    (goblins--render)
    (goblins-test--goto "docker")
    (goblins-details)
    (should (string-match-p "Docker engine" (buffer-string)))
    (should (string-match-p "Private engine; delete data on exit" (buffer-string)))))

;; Dev shell refreshes: the frontend assembles summary and diff sections from
;; structured data.
(defun goblins-test--devshell-request ()
  (let ((request (goblins-test--request "devshell")))
    (setq request (plist-put request :kind "devshell")
          request (plist-put request :package "refresh")
          request (plist-put request :preview
                             (list :kind "devshell" :reference "/src" :from 1 :to 2
                                   :attention [(:kind "new-input" :input "extra" :source "github:a/b")]
                                   :files [(:path "README.org" :added 1 :removed 0)
                                           (:path "flake.nix" :added 1 :removed 1)]
                                   :inputs [(:name "extra" :change "added" :old nil
                                             :new (:source "github:a/b" :id "1a2b3c4" :date nil))]
                                   :packages [(:name "rustc" :change "changed" :old ["1.89.0"] :new ["1.90.1"])]
                                   :env [] :fetch 2 :build 0 :download "1 MiB"
                                   :incoming [(:action "fetch" :name "glibc" :versions ["2.42"])]
                                   :diff (concat "diff --git a/README.org b/README.org\n"
                                                 "@@ -0,0 +1 @@\n+notes\n"
                                                 "diff --git a/flake.nix b/flake.nix\n--- a/flake.nix\n+++ b/flake.nix\n"
                                                 "@@ -1 +1 @@\n-a\n+b\e[2J\n"))))
    request))

(defun goblins-test--sections (class)
  "Alist of (VALUE . HIDDEN) for sections of CLASS in the buffer."
  (let (found)
    (cl-labels ((walk (section)
                  (when (eq (eieio-object-class section) class)
                    (push (cons (oref section value) (oref section hidden)) found))
                  (mapc #'walk (oref section children))))
      (walk magit-root-section))
    found))

(ert-deftest goblins-devshell-generated-preview-contract-fixture ()
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :null-object nil)))
         (preview (plist-get fixtures :devshell_preview))
         (request (goblins-test--devshell-request)))
    (setf (plist-get preview :reference) (concat (plist-get preview :reference) "\e[2J"))
    (setf (plist-get request :preview) preview)
    (goblins-test--buffer
      (setq goblins--snapshot (goblins-test--snapshot request))
      (goblins--render)
      (goblins-test--goto "devshell")
      (goblins-details)
      (let ((text (buffer-string)))
        (dolist (expected '("generation 1 → 2" "input 'nixpkgs'" "new input 'extra'"
                            "nixConfig" "2 derivation(s)" "shellHook changed"
                            "hello 2.12 → 2.13" "long value; see the diff"
                            "1.5 MiB" "Incoming  2 packages"))
          (should (string-match-p (regexp-quote expected) text)))
        (should-not (string-match-p "\e" text))))))

(ert-deftest goblins-devshell-summary-and-diff-sections ()
  (goblins-test--buffer
    (setq goblins--snapshot (goblins-test--snapshot (goblins-test--devshell-request)))
    (goblins--render)
    (goblins-test--goto "devshell")
    (goblins-details)
    (let ((text (buffer-string)))
      (should (string-match-p "^Dev shell refresh /src · generation 1 → 2" text))
      (should (string-match-p "Attention ! new input 'extra' from github:a/b" text))
      (should (string-match-p "Source    flake.nix \\+1 -1" text))
      (should (string-match-p "1 other file changed" text))
      (should (string-match-p "Packages  \\[C\\] rustc 1.89.0 → 1.90.1" text))
      (should (string-match-p "Incoming  1 package" text))
      (should (string-match-p "+b\\\\u001b\\[2J" text))
      (should-not (string-match-p "\e" text))
      ;; Nix changes come first; other files form their own collapsed section.
      (should (< (string-match "^Nix changes (1 file)" text)
                 (string-match "^Other changes (1 file)" text))))
    (should (equal (goblins-test--sections 'goblins-diff-section)
                   '(((other-diff "devshell") . t) ((nix-diff "devshell") . nil))))
    (should (equal (cdr (assoc '("devshell" "flake.nix")
                               (goblins-test--sections 'goblins-diff-file-section)))
                   nil))
    ;; Colors: old versions removed, new ones added, keys highlighted.
    (goto-char (point-min))
    (search-forward "1.89.0")
    (should (eq (get-text-property (1- (point)) 'font-lock-face) 'goblins-removed))
    (search-forward "1.90.1")
    (should (eq (get-text-property (1- (point)) 'font-lock-face) 'goblins-added))
    (goto-char (point-min))
    (search-forward "Packages")
    (should (eq (get-text-property (1- (point)) 'font-lock-face) 'goblins-key))
    (search-forward "+b")
    (should (memq (get-text-property (point) 'font-lock-face) '(magit-diff-added diff-added)))
    ;; TAB folds the summary, and expanded sections survive updates.
    (goto-char (point-min))
    (search-forward "Dev shell refresh")
    (goblins-toggle-section)
    (should (cdar (goblins-test--sections 'goblins-summary-section)))
    (goblins-toggle-section)
    (goto-char (point-min))
    (re-search-forward "^Other changes")
    (goblins-toggle-section)
    (goblins--render)
    (should (equal (cdr (assoc '(other-diff "devshell") (goblins-test--sections 'goblins-diff-section)))
                   nil))))

(ert-deftest goblins-details-retain-identity-and-never-target-a-replacement ()
  (goblins-test--buffer
    (goblins-test--goto "a")
    (goblins-details)
    (setq goblins--snapshot (goblins-test--snapshot (goblins-test--request "b")))
    (goblins--render)
    (should (string-match-p "no longer retained" (buffer-string)))
    (let ((goblins--connection 'test))
      (should-error (goblins-accept) :type 'user-error))
    (goblins-back)
    (should (= (point) (point-min)))))

(ert-deftest goblins-default-visibility ()
  (goblins-test--buffer
    (setq goblins--snapshot (goblins-test--snapshot
                             (goblins-test--request "a")
                             (goblins-test--request "old" "denied")))
    (goblins--render)
    (let* ((group (lambda (value)
                    (magit-get-section `((goblins-section . ,value) (goblins-section . root)))))
           (agents (funcall group '(directory . "")))
           (pending (funcall group 'pending))
           (history (funcall group 'recent)))
      (should-not (oref agents hidden))
      (should-not (oref pending hidden))
      (should (oref history hidden))
      (should-not (string-match-p "Session:\\|Startup:\\|Reason:" (buffer-string))))
    ;; Newly arriving requests also start folded, without reopening history.
    (setq goblins--snapshot (goblins-test--snapshot
                             (goblins-test--request "a")
                             (goblins-test--request "b")
                             (goblins-test--request "old" "denied")))
    (goblins--render)
    (goblins-test--goto "b")
    (should-not (string-match-p "Reason:" (buffer-string)))
    (should (oref (magit-get-section '((goblins-section . recent) (goblins-section . root))) hidden))))

(ert-deftest goblins-evil-bindings ()
  (skip-unless (require 'evil nil t))
  (goblins-test--buffer
    (evil-local-mode 1)
    (unwind-protect
        (progn
          (should (evil-normal-state-p))
          (should-not (eq (key-binding (kbd "s")) #'goblins-start-server))
          (should-not (eq (key-binding (kbd "S")) #'goblins-stop-server))
          (dolist (binding '(("j" . magit-section-forward)
                             ("k" . magit-section-backward)
                             ("h" . magit-section-hide)
                             ("l" . magit-section-show)
                             ("TAB" . goblins-toggle-section)
                             ("<tab>" . goblins-toggle-section)
                             ("RET" . goblins-status-dwim)
                             ("=" . goblins-details)
                             ("t" . goblins-visit)
                             ("b" . goblins-back)
                             ("za" . goblins-toggle-section)
                             ("a" . goblins-accept)
                             ("d" . goblins-deny)
                             ("r" . goblins-refresh)
                             ("gr" . goblins-refresh)
                             ("R" . goblins-run)
                             ("q" . goblins-quit)
                             ("gg" . evil-goto-first-line)
                             ("G" . evil-goto-line)))
            (should (eq (key-binding (kbd (car binding))) (cdr binding)))))
      (evil-local-mode -1))))

(ert-deftest goblins-stopped-agents-have-collapsed-history ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (plist-put goblins--snapshot :sessions
                     (vconcat (mapcar (lambda (state)
                                        (list :id state :agent_name state
                                              :name "shell" :state state))
                                      '("starting" "running" "stopping" "stopped" "failed")))))
    (goblins--render)
    (let* ((agents (magit-get-section '((goblins-section . (directory . "")) (goblins-section . root))))
           (stopped (magit-get-section '((goblins-section . stopped) (goblins-section . root)))))
      (should (equal (mapcar (lambda (s) (oref s value)) (oref agents children))
                     '("starting" "running" "stopping")))
      (should (equal (mapcar (lambda (s) (oref s value)) (oref stopped children))
                     '("stopped" "failed")))
      (should (oref stopped hidden))
      (should (invisible-p (marker-position (oref (car (oref stopped children)) start))))
      (goblins-test--goto-agent "running")
      (plist-put (aref (plist-get goblins--snapshot :sessions) 1) :state "stopped")
      (goblins--render)
      (should (= (point) (point-min)))
      (setq stopped (magit-get-section '((goblins-section . stopped) (goblins-section . root))))
      (should (= 3 (length (oref stopped children))))
      (should (oref stopped hidden))
      (magit-section-show stopped)
      (goblins--render)
      (should-not (oref (magit-get-section '((goblins-section . stopped) (goblins-section . root)))
                        hidden)))))

(ert-deftest goblins-decisions-use-displayed-identities ()
  (dolist (approved '(t nil))
    (goblins-test--buffer
      (goblins-test--goto "a")
      (let (sent)
        (cl-letf (((symbol-function 'goblins--request)
                   (lambda (method params _callback) (setq sent (list method params)))))
          (let ((goblins--connection 'test))
            (goblins--decide approved)
            (should-error (goblins--decide approved) :type 'user-error)))
        (should (equal sent
                       (list 'permissions.decide
                             (list :session "session-a" :request "a"
                                   :approval "approval-a"
                                   :approved (if approved t :json-false)))))))))

(ert-deftest goblins-refresh-approval-waits-for-its-preview ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (goblins-test--snapshot
           (append (list :kind "devshell") (goblins-test--request "a"))))
    (goblins--render)
    (goblins-test--goto "a")
    (let (sent)
      (cl-letf (((symbol-function 'goblins--request)
                 (lambda (method params _callback) (setq sent (list method params)))))
        (let ((goblins--connection 'test))
          (should-error (goblins--decide t) :type 'user-error)
          (should-not sent)
          ;; Denial still cancels the evaluation.
          (goblins--decide nil)
          (should (equal (plist-get (cadr sent) :approved) :json-false)))))))

(ert-deftest goblins-update-cannot-retarget-a-decision ()
  (goblins-test--buffer
    (goblins-test--goto "a")
    ;; A is evicted; B occupies the same row in a replacement snapshot.
    (goblins--changed nil 'state.changed
                     (list :subscription "subscription-a" :sequence 2
                           :snapshot (goblins-test--snapshot (goblins-test--request "b"))))
    (let ((goblins--connection 'test))
      (should-error (goblins-accept) :type 'user-error))
    (should (= (point) (point-min)))
    (goblins-test--goto "b")
    ;; A newly inserted row before B must preserve selection of B.
    (setq goblins--snapshot (goblins-test--snapshot
                             (goblins-test--request "c") (goblins-test--request "b")))
    (goblins--render)
    (should (equal (oref (magit-current-section) value) "b"))
    ;; A completed request moves to history and must not select its successor.
    (setq goblins--snapshot (goblins-test--snapshot
                             (goblins-test--request "b" "denied")
                             (goblins-test--request "c")))
    (goblins--render)
    (should (= (point) (point-min)))))

(ert-deftest goblins-escapes-untrusted-display-text ()
  (should (equal (goblins--safe "line\n\t\e\u202e")
                 "line\\u000a\\u0009\\u001b\\u202e")))

(defun goblins-test--goto-agent (id)
  (cl-labels ((find-agent (section)
                (if (and (object-of-class-p section 'goblins-agent-section)
                         (equal (oref section value) id))
                    section
                  (cl-some #'find-agent (oref section children)))))
    (let ((section (find-agent magit-root-section)))
      (should section)
      (goto-char (oref section start)))))

(ert-deftest goblins-flat-agents-preserve-identity-and-move-stopped-ones ()
  (goblins-test--buffer
    (setq goblins--snapshot
          '(:sessions [(:id "leaf" :agent_name "leaf" :name "shell" :state "running")
                       (:id "chief" :agent_name "chief" :name "shell" :state "running")
                       (:id "kid" :agent_name "kid" :name "shell" :state "running"
                        :created_by (:id "chief" :agent_name "chief"))]
            :permissions []))
    (goblins--render)
    (should (string-match-p "no directory  no raid\n  · +› +leaf .*running.*\n  · +› +chief .*running.*\n  · +› +kid .*running"
                            (buffer-string)))
    (should-not (string-match-p "host\\|├\\|└" (buffer-string)))
    (goblins-test--goto-agent "kid")
    (should (equal (oref (oref (magit-current-section) parent) value) '(directory . "")))
    ;; A goblin inserted ahead of the selected one cannot move selection.
    (plist-put goblins--snapshot :sessions
               (vconcat [(:id "new" :agent_name "new" :name "shell" :state "running")]
                        (plist-get goblins--snapshot :sessions)))
    (goblins--render)
    (should (equal (oref (magit-current-section) value) "kid"))
    ;; A stopped goblin moves to collapsed history, whoever created it.
    (plist-put (aref (plist-get goblins--snapshot :sessions) 2) :state "stopped")
    (goblins--render)
    (should (string-match-p "Stopped (1)" (buffer-string)))
    (goblins-test--goto-agent "chief")
    (should (equal (oref (oref (magit-current-section) parent) value) 'stopped))
    (should (invisible-p (point)))
    (goblins-test--goto-agent "kid")
    (should (equal (oref (oref (magit-current-section) parent) value) '(directory . "")))
    ;; Details name the goblin's creator and its auto-approved packages.
    (plist-put (aref (plist-get goblins--snapshot :sessions) 3) :auto_approve ["jq" "ripgrep"])
    (goblins--render)
    (goblins-test--goto-agent "kid")
    (goblins-details)
    (should (string-match-p "Created by: +chief" (buffer-string)))
    (should (string-match-p "Auto: +jq, ripgrep" (buffer-string)))
    (should-not (string-match-p "Parent" (buffer-string)))))

(ert-deftest goblins-request-labels-use-agent-names ()
  (goblins-test--buffer
    (plist-put (aref (plist-get goblins--snapshot :sessions) 0) :agent_name "gribble")
    (goblins--render)
    (should (string-match-p "◆ gribble +packages +hello" (buffer-string)))))

(ert-deftest goblins-terminal-links-use-session-identities ()
  (goblins-test--buffer
    (let* ((status (current-buffer))
           (terminal (generate-new-buffer " *goblins test terminal*"))
           (goblins--terminal-buffers (make-hash-table :test #'equal))
           (key (list goblins--directory goblins--instance "session-a")))
      (unwind-protect
          (progn
            (goblins-test--goto-agent "session-a")
            (should-error (goblins-visit) :type 'user-error)
            (puthash key terminal goblins--terminal-buffers)
            (goblins--render)
            (goblins-visit)
            (should (eq (current-buffer) terminal))
            (set-buffer status)
            (let ((goblins--instance "new-daemon"))
              (should-not (goblins--terminal-buffer "session-a")))
            (let ((goblins--directory "/another/server"))
              (should-not (goblins--terminal-buffer "session-a")))
            (kill-buffer terminal)
            (should-not (goblins--terminal-buffer "session-a")))
        (when (buffer-live-p terminal) (kill-buffer terminal))))))

;; Launches start at the project.el root and may use its flake as the dev shell.
(ert-deftest goblins-run-launches-from-the-project-root ()
  (let* ((root (file-name-as-directory (make-temp-file "goblins-project" t)))
         (sub (file-name-as-directory (expand-file-name "sub" root)))
         (outside (file-name-as-directory (make-temp-file "goblins-outside" t)))
         (project-find-functions
          (list (lambda (dir)
                  (and (string-prefix-p root (expand-file-name dir))
                       (cons 'transient root)))))
         prompts answer)
    (unwind-protect
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (prompt) (push prompt prompts) answer)))
          (make-directory sub)
          (let ((default-directory sub))
            ;; No flake.nix at the root: no question, no dev shell.
            (should (equal (goblins--launch-location) (cons root nil)))
            (should-not prompts)
            (write-region "{}" nil (expand-file-name "flake.nix" root))
            (should (equal (goblins--launch-location) (cons root nil)))
            (should (string-match-p "flake\\.nix as the dev shell\\? \\'" (car prompts)))
            (setq answer t)
            (should (equal (goblins--launch-location)
                           (cons root (directory-file-name (file-truename root)))))
            ;; A configuration with allowNix runs nix develop itself.
            (setq prompts nil)
            (should (equal (goblins--launch-location t) (cons root nil)))
            (should-not prompts))
          (setq prompts nil)
          ;; Outside a project: the current directory, never a dev shell.
          (write-region "{}" nil (expand-file-name "flake.nix" outside))
          (let ((default-directory outside))
            (should (equal (goblins--launch-location) (cons outside nil)))
            (should-not prompts)))
      (delete-directory root t)
      (delete-directory outside t))))

;; The project's goblins-project-dev-shell decides goblins-run's dev shell
;; without a question, except for ask, which asks as unset does.
(ert-deftest goblins-run-dev-shell-follows-the-project ()
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "goblins-project" t))))
         (project-find-functions (list (lambda (_) (cons 'transient root))))
         (flake (directory-file-name root))
         prompts said)
    (unwind-protect
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt prompts) t))
                  ((symbol-function 'message)
                   (lambda (format &rest arguments)
                     (setq said (apply #'format-message format arguments)))))
          (let ((default-directory root))
            ;; No flake.nix: t launches without a dev shell and says so.
            (should (equal (goblins--launch-location nil t) (cons root nil)))
            (should (equal said (format "No flake.nix in %s; launching without a dev shell"
                                        (abbreviate-file-name flake))))
            (write-region "{}" nil (expand-file-name "flake.nix" root))
            (should (equal (goblins--launch-location nil t) (cons root flake)))
            (should (equal (goblins--launch-location nil 'none) (cons root nil)))
            (should-not prompts)
            (should (equal (goblins--launch-location nil 'ask) (cons root flake)))
            (should (equal (length prompts) 1))
            ;; allowNix wins over the project.
            (setq prompts nil)
            (should (equal (goblins--launch-location t t) (cons root nil)))
            (should (equal (goblins--launch-location t 'ask) (cons root nil)))
            (should-not prompts)))
      (delete-directory root t))))

;; The server lists a box as running Nix itself, like allowNix.
(ert-deftest goblins-run-launches-a-box-without-a-dev-shell-or-a-question ()
  (let* ((root (file-name-as-directory (file-truename (make-temp-file "goblins-project" t))))
         (project-find-functions (list (lambda (_) (cons 'transient root))))
         (goblins--run-configuration "box-codex")
         launched)
    (unwind-protect
        (progn
          (write-region "{}" nil (expand-file-name "flake.nix" root))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (ert-fail prompt)))
                    ((symbol-function 'goblins--require-ghostel) #'ignore)
                    ((symbol-function 'goblins--resolve-directory) (lambda (&rest _) "/daemon"))
                    ((symbol-function 'goblins--check-launch-directory) #'ignore)
                    ((symbol-function 'goblins--configurations)
                     (lambda (_)
                       (goblins--configuration-result
                        '(:configuration "/generation" :targets
                          [(:name "box-codex" :description "" :nix t :scope nil
                            :allowed_scopes [] :options nil)]))))
                    ((symbol-function 'goblins--launch)
                     (lambda (_daemon name _configuration cwd dev-shell &rest _)
                       (push (list name cwd dev-shell) launched))))
            (dolist (value '(nil t ask))
              (cl-letf (((symbol-function 'goblins--project-values)
                         (lambda (&rest _) `((goblins-project-dev-shell . ,value)))))
                (goblins-run root))))
          (should (equal launched (make-list 3 (list "box-codex" root nil)))))
      (delete-directory root t))))

(ert-deftest goblins-run-reads-the-project-dev-shell ()
  (with-temp-buffer
    (dolist (value '(nil t none ask))
      (goblins-test--asking '("claude")
        (setq project-dev-shell value)
        (goblins-run "/src/app")
        (should (eq dev-shell-asked value))
        ;; Scope and dev shell come from one read, so Emacs asks once.
        (should (= project-reads 1))))
    ;; Values only a preset member may have are refused before anything is
    ;; asked or launched.
    (dolist (value '(always never "." yes))
      (goblins-test--asking '("claude")
        (setq project-dev-shell value)
        (should (equal (cadr (should-error (goblins-run "/src/app") :type 'user-error))
                       (format "goblins-project-dev-shell is t, none or ask, not %S" value)))
        (should-not prompts)
        (should-not launched)))
    ;; The status buffer reads no project values.
    (goblins-status-mode)
    (goblins-test--asking '("claude")
      (setq project-dev-shell 'none)
      (let ((default-directory "/src/app/")
            (goblins--directory "/tmp/goblins-test"))
        (goblins-run))
      (should-not dev-shell-asked))))

(ert-deftest goblins-completion-enter-selects-displayed-default ()
  (let ((completing-read-function #'completing-read-default))
    ;; Exercise Emacs' completion/default handling, not a mocked choice.
    (cl-letf (((symbol-function 'read-from-minibuffer)
               (lambda (&rest _) "")))
      (should (equal (goblins--read-configuration '("shell")) "shell"))
      (should (equal (goblins--read-configuration '("codex" "shell")) "codex")))
    (cl-letf (((symbol-function 'read-from-minibuffer)
               (lambda (&rest _) "shell")))
      (should (equal (goblins--read-configuration '("codex" "shell")) "shell")))))

(defun goblins-test-resume-live ()
  "Resume the recorded conversation GOBLINS_TEST_RECORD from a real daemon's
history, without a terminal; print the new goblin's ID."
  (let ((goblins-executable (getenv "GOBLINS_APP"))
        (goblins-state-directory (getenv "GOBLINS_TEST_STATE"))
        (record (getenv "GOBLINS_TEST_RECORD"))
        offered opened annotation)
    (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
              ((symbol-function 'goblins--open-terminal)
               (lambda (session agent cwd &optional _) (setq opened (list session agent cwd))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (let ((choices (all-completions "" table)))
                   (setq offered (mapcar #'substring-no-properties choices)
                         annotation (funcall (completion-metadata-get
                                              (completion-metadata "" table nil) 'annotation-function)
                                             (car choices)))
                   (car choices)))))
      (call-interactively #'goblins-resume))
    (should (equal offered '("resumable: Plan the resume")))
    (should (string-match-p (concat record " .*shell .*\\+hello") (substring-no-properties annotation)))
    ;; Launched without a directory, as the record shows, it opens in home.
    (should (equal (cdr opened) (list "resumable" (expand-file-name "~/"))))
    (with-current-buffer (goblins--status-buffer)
      (goblins-test--wait (lambda () (null goblins--resuming)) 60))
    (princ (format "RESUMED %s\n" (car opened)))))

(defun goblins-test-run-live ()
  "Launch real goblins in the installed Ghostel, with no package downloads."
  (require 'ghostel)
  (let* ((goblins-executable (getenv "GOBLINS_APP"))
        (goblins-state-directory (getenv "GOBLINS_TEST_STATE"))
        (default-directory (file-name-as-directory (getenv "GOBLINS_TEST_WORKSPACE")))
        ;; Launch from the workspace itself, even if a directory above it
        ;; looks like a project (an empty /tmp/.git is enough for project.el).
        (project-find-functions nil)
        (ghostel-query-before-killing nil)
        (completing-read-function #'completing-read-default)
        (source (generate-new-buffer " *goblins launch notes*"))
        terminals status initial-count)
    (unwind-protect
        (progn
          (goblins-status)
          (setq status (current-buffer))
          (goblins-test--wait (lambda () goblins--subscription))
          (setq initial-count (length (plist-get goblins--snapshot :sessions)))
          (pop-to-buffer source)
          (insert "Unrelated launch notes")
          (setq buffer-read-only t)
          ;; Press Enter without typing: the configured default must launch.
          (cl-letf (((symbol-function 'read-from-minibuffer)
                     (lambda (&rest _) "")))
            (push (goblins-run) terminals)
            ;; The second is a bridged terminal fed by attach --snapshot.
            (let ((goblins-terminal-snapshot t))
              (push (goblins-run) terminals)))
          (should (equal (with-current-buffer source (buffer-string)) "Unrelated launch notes"))
          (should-not (equal (buffer-local-value 'goblins--session-key (car terminals))
                             (buffer-local-value 'goblins--session-key (cadr terminals))))
          (with-current-buffer (car terminals)
            (should (derived-mode-p 'ghostel-mode))
            (should (process-live-p goblins--bridge))
            (ghostel-send-string "printf ghostel-run-ok > emacs-launch.txt\n"))
          (goblins-test--wait
           (lambda () (file-exists-p (expand-file-name "emacs-launch.txt"
                                                       (getenv "GOBLINS_TEST_WORKSPACE")))) 60)
          (pop-to-buffer status)
          (goblins-test--wait (lambda () (= (+ initial-count 2) (length (plist-get goblins--snapshot :sessions)))))
          (dolist (terminal terminals)
            (let ((id (nth 2 (buffer-local-value 'goblins--session-key terminal))))
              (goblins-test--goto-agent id)
              (call-interactively (key-binding (kbd "t")))
              (should (eq (current-buffer) terminal))
              (pop-to-buffer status)))
          (goblins-test--goto-agent (getenv "GOBLINS_TEST_EXTERNAL"))
          (should-error (goblins-visit) :type 'user-error)
          ;; Closing/reopening the status view retains the internal association.
          (kill-buffer status)
          (goblins-status)
          (setq status (current-buffer))
          (goblins-test--wait (lambda () goblins--subscription))
          (let* ((terminal (car terminals))
                 (key (buffer-local-value 'goblins--session-key terminal)))
            (should (eq (goblins--terminal-buffer (nth 2 key)) terminal))
            (kill-buffer terminal)
            (should-not (gethash key goblins--terminal-buffers))))
      (dolist (terminal terminals)
        (when (buffer-live-p terminal) (kill-buffer terminal)))
      (when (buffer-live-p status) (kill-buffer status))
      (kill-buffer source))))

(ert-deftest goblins-disconnected-actions-and-decision-outcomes ()
  (goblins-test--buffer
    (goblins--fail "Disconnected")
    (should (string-match-p "r to reconnect" goblins--notice))
    (should-not (string-match-p "outcome unknown" goblins--notice))
    (puthash "a" t goblins--decisions)
    (goblins--fail "Disconnected")
    (should (string-match-p "outcome unknown" goblins--notice))
    (puthash "a" 'acknowledged goblins--decisions)
    (goblins--fail "Disconnected")
    (should-not (string-match-p "outcome unknown" goblins--notice))))

(ert-deftest goblins-server-start-missing-executable ()
  (goblins-test--buffer
    (setq goblins--subscription nil goblins--snapshot nil)
    (let ((goblins-executable "/nonexistent/goblins-test-executable"))
      (goblins-start-server)
      (should-not goblins--server-process)
      (should-not goblins--connection)
      (should (string-match-p "Cannot start server" goblins--notice))
      (should (string-match-p "r to reconnect" goblins--notice))
      (should (string-match-p "Server not running\n.*\nCannot start server" (buffer-string))))))

(defmacro goblins-test--outside-status (&rest body)
  (declare (indent 0))
  `(let ((directory (make-temp-file "goblins-outside-" t)))
     (unwind-protect
         (save-window-excursion
           (with-temp-buffer
             (text-mode)
             (insert "Keep my notes\n")
             (set-buffer-modified-p nil)
             (setq buffer-read-only t)
             (let ((source (current-buffer))
                   (goblins-state-directory directory))
               ,@body
               (should (buffer-live-p source))
               (with-current-buffer source
                 (should (equal (buffer-string) "Keep my notes\n"))
                 (should (eq major-mode 'text-mode))
                 (should-not (buffer-modified-p))
                 (should buffer-read-only)))))
       (when-let* ((status (get-buffer (format "*Goblins: %s*" directory))))
         (kill-buffer status))
       (delete-directory directory))))

(ert-deftest goblins-server-commands-preserve-unrelated-buffers ()
  (dolist (command '(goblins-start-server goblins-stop-server goblins-refresh goblins-status))
    (goblins-test--outside-status
      (let ((goblins-executable "/nonexistent/goblins-test-executable"))
        (call-interactively command)
        (should (derived-mode-p 'goblins-status-mode))
        (should (equal goblins--directory directory))
        (should-not (eq (current-buffer) source))
        (should-not (string-match-p "stringp, nil" (buffer-string)))))))

(ert-deftest goblins-ensure-server-never-displays-status ()
  (goblins-test--outside-status
    (let ((goblins-executable "/nonexistent/goblins-test-executable")
          (windows (window-list))
          echoed)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format format args) echoed))))
        (call-interactively #'goblins-ensure-server))
      (should (eq (current-buffer) source))
      (should (equal (window-list) windows))
      (should (string-match-p "Cannot start server" (car echoed)))
      (with-current-buffer (goblins--status-buffer)
        (should-not goblins--server-process)
        (goblins--cancel-reconnect)
        ;; Connected: nothing to start.
        (setq goblins--subscription "s")
        (cl-letf (((symbol-function 'goblins--server-command)
                   (lambda (&rest _) (error "Started a running server"))))
          (goblins-ensure-server))))))

(ert-deftest goblins-quit-outside-status-only-closes-status ()
  (goblins-test--outside-status
    (let ((status (goblins--status-buffer)))
      (goblins-quit)
      (should-not (buffer-live-p status))
      (should (eq (current-buffer) source))
      ;; Repeating quit without any status view must also leave the caller alone.
      (goblins-quit))))

(ert-deftest goblins-visit-outside-status-chooses-local-terminals ()
  (goblins-test--outside-status
    (let ((terminal (generate-new-buffer " *goblins chosen terminal*"))
          (goblins--terminal-buffers (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            (puthash (list directory "daemon-a" "session-a") terminal goblins--terminal-buffers)
            (puthash '("/other-server" "daemon-b" "session-b") source goblins--terminal-buffers)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt choices &rest _)
                         (should (= 1 (length choices)))
                         (caar choices))))
              (goblins-visit)
              (should (eq (current-buffer) terminal))))
        (kill-buffer terminal)))))

(defun goblins-test--decide-from-notes (directory request approved)
  "Select REQUEST from outside status and verify that the caller survives."
  (let ((goblins-state-directory directory)
        (source (generate-new-buffer " *goblins approval notes*")))
    (unwind-protect
        (progn
          (pop-to-buffer source)
          (insert "Unrelated notes")
          (setq buffer-read-only t)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt choices &rest _)
                       (cl-find request (goblins-test--choices choices)
                                :key (lambda (c) (get-text-property 0 'goblins-request c))
                                :test #'equal))))
            (call-interactively (if approved #'goblins-accept #'goblins-deny)))
          (should (derived-mode-p 'goblins-status-mode))
          (should (equal (with-current-buffer source (buffer-string)) "Unrelated notes")))
      (kill-buffer source))))

(ert-deftest goblins-decision-disconnect-is-not-a-rejection ()
  (dolist (running '(t nil))
    (goblins-test--buffer
      (puthash "a" t goblins--decisions)
      (let ((goblins--connection 'test)
            callback)
        (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                  ((symbol-function 'jsonrpc-async-request)
                   (lambda (_connection _method _params &rest args)
                     (setq callback (plist-get args :error-fn))))
                  ((symbol-function 'jsonrpc-running-p) (lambda (_) running))
                  ((symbol-function 'goblins--disconnect) #'ignore))
          (goblins--request 'permissions.decide '(:request "a") #'ignore)
          (funcall callback '(:code -1 :message "Server died"))
          (should (eq (not running)
                      (not (null (string-match-p "outcome unknown" goblins--notice))))))))))

(defun goblins-test-start-live ()
  "Start a real server without first opening its status buffer."
  (let ((goblins-executable (getenv "GOBLINS_APP"))
        (goblins-state-directory (getenv "GOBLINS_TEST_STATE"))
        (source (generate-new-buffer " *goblins server notes*")))
    (unwind-protect
        (progn
          (pop-to-buffer source)
          (insert "Unrelated notes")
          (setq buffer-read-only t)
          (call-interactively #'goblins-start-server)
          (should (derived-mode-p 'goblins-status-mode))
          (should (process-live-p goblins--server-process))
          (should-error (goblins-start-server) :type 'user-error)
          (goblins-test--wait (lambda () goblins--subscription))
          (should-not goblins--server-process)
          (should (equal goblins--notice "Connected"))
          ;; Starting an already running server is harmless and reconnects.
          (let ((instance goblins--instance))
            (goblins-start-server)
            (goblins-test--wait (lambda () (not goblins--server-process)))
            (goblins-test--wait (lambda () goblins--subscription))
            (should (equal goblins--instance instance))
            (pop-to-buffer source)
            (call-interactively #'goblins-stop-server)
            (should (derived-mode-p 'goblins-status-mode))
            (should (equal (with-current-buffer source (buffer-string)) "Unrelated notes"))
            (should-not goblins--connection)
            (should-error (goblins-start-server) :type 'user-error)
            (goblins-test--wait (lambda () (not goblins--server-process)))
            (should (equal goblins--notice "Server stopped"))
            (should-not goblins--snapshot)
            ;; A stopped server's client says how to start it.
            (goblins-refresh)
            (goblins-test--wait
             (lambda () (string-prefix-p "Cannot connect: start the server" goblins--notice)))
            (goblins-start-server)
            (goblins-test--wait (lambda () goblins--subscription))
            (should-not (equal goblins--instance instance))
            ;; Ensuring leaves the running server and its connection alone,
            (let ((status (current-buffer))
                  (connection goblins--connection))
              (pop-to-buffer source)
              (goblins-ensure-server)
              (should (eq (current-buffer) source))
              (with-current-buffer status
                (should-not goblins--server-process)
                (should (eq goblins--connection connection))
                ;; and starts a stopped one without showing its status.
                (goblins-stop-server)
                (goblins-test--wait (lambda () (not goblins--server-process))))
              (quit-windows-on status)
              (goblins-ensure-server)
              (should (eq (current-buffer) source))
              (should-not (get-buffer-window status t))
              (with-current-buffer status
                (goblins-test--wait (lambda () goblins--subscription))
                (should (equal goblins--notice "Connected"))))))
      (when (derived-mode-p 'goblins-status-mode) (kill-buffer (current-buffer)))
      (kill-buffer source))))

;; Run against an isolated real daemon from tests/test_emacs.py.
(defun goblins-test-live ()
  (let ((directory (getenv "GOBLINS_TEST_STATE")))
    (unwind-protect
        (progn
          (goblins-status directory)
          (goblins-test--wait (lambda () goblins--subscription))
          (should (string-match-p (or (getenv "GOBLINS_TEST_ACCEPT_AGENT") "snikk") (buffer-string)))
          (should-not (string-match-p "Try a live grant 🐟" (buffer-string)))
          (goblins-test--goto (getenv "GOBLINS_TEST_ACCEPT"))
          (goblins-details)
          (should (string-match-p "Try a live grant 🐟" (buffer-string)))
          (goblins-back)
          (goblins-test--decide-from-notes directory (getenv "GOBLINS_TEST_ACCEPT") t)
          (goblins-test--wait
           (lambda () (cl-find "ready" (plist-get goblins--snapshot :permissions)
                               :key (lambda (r) (plist-get r :state)) :test #'equal)))
          (goblins-test--decide-from-notes directory (getenv "GOBLINS_TEST_DENY") nil)
          (goblins-test--wait
           (lambda () (cl-find "denied" (plist-get goblins--snapshot :permissions)
                               :key (lambda (r) (plist-get r :state)) :test #'equal)))
          (goblins-refresh)
          (goblins-test--wait (lambda () goblins--subscription))
          (should (= 2 (length (seq-filter
                                  (lambda (session) (equal (plist-get session :state) "running"))
                                  (append (plist-get goblins--snapshot :sessions) nil)))))
          (let ((connection goblins--connection))
            (kill-buffer (current-buffer))
            (should-not (jsonrpc-running-p connection))))
      (when (derived-mode-p 'goblins-status-mode) (kill-buffer (current-buffer))))))

(defun goblins-test--wait (predicate &optional timeout)
  (let ((deadline (+ (float-time) (or timeout 30))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun goblins-test--wait-text (regexp &optional timeout)
  "Wait until the current buffer matches REGEXP; on a timeout fail with its text."
  (let ((deadline (+ (float-time) (or timeout 30))))
    (while (and (not (string-match-p regexp (buffer-string))) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (unless (string-match-p regexp (buffer-string))
      (ert-fail (list 'buffer 'lacks regexp (buffer-name) (buffer-string))))))

(defun goblins-test-activity-live ()
  "Report sandbox activity through the CLI and observe subscribed GUI updates."
  (let ((id (getenv "GOBLINS_TEST_AGENT")) source info
        (sidebar (generate-new-buffer " *goblins activity sidebar*")))
    (unwind-protect
        (progn
          (goblins-status (getenv "GOBLINS_TEST_STATE"))
          (setq source (current-buffer))
          (goblins-test--wait (lambda () goblins--subscription))
          (setq info (goblins--info-buffer source id))
          (with-current-buffer sidebar
            (goblins-sidebar-mode)
            (setq goblins--sidebar-source source
                  goblins--directory (getenv "GOBLINS_TEST_STATE")
                  ;; The activity lines are a goblin's details.
                  goblins--sidebar-view 'all)
            (goblins--sidebar-render))
          (dolist (state '("working" "waiting-input" "idle"))
            (should (= 0 (call-process (getenv "GOBLINS_APP") nil nil nil
                                      "--state-dir" (getenv "GOBLINS_TEST_STATE")
                                      "exec" id "--" "/run/goblins/bin/goblins"
                                      "set-state" state)))
            (with-current-buffer source
              (goblins-test--wait
               (lambda ()
                 (equal state (plist-get
                               (cl-find id (plist-get goblins--snapshot :sessions)
                                        :key (lambda (s) (plist-get s :id)) :test #'equal)
                               :agent_state))))
              ;; The overview says it in a word.
              (should (string-match-p (pcase state
                                        ("working" "● +› +[a-z]+ .*working")
                                        ("waiting-input" "◐ +› +[a-z]+ .*needs input")
                                        ("idle" "○ +› +[a-z]+ .*idle"))
                                      (buffer-string))))
            (with-current-buffer info
              (should (string-match-p (concat "Activity +" state) (buffer-string))))
            (with-current-buffer sidebar
              (should (string-match-p (pcase state
                                        ("working" "◐ working · <1m")
                                        ("waiting-input" "◆ needs input · <1m")
                                        ("idle" "○ idle · <1m"))
                                      (buffer-string))))))
      (dolist (buffer (list sidebar info source))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

;;; Workspace sidebar

(defun goblins-test--choices (collection)
  "The candidates of COLLECTION, a completion table, in order."
  (all-completions "" collection))

(defun goblins-test--session (id &rest props)
  (append props
          (list :id id :agent_name id :name "shell" :state "running"
                :initial_packages [] :packages [])))

(defmacro goblins-test--sidebar (sessions &rest body)
  "Run BODY in a sidebar rendering SESSIONS from a fake status buffer."
  (declare (indent 1))
  `(let ((source (generate-new-buffer " *goblins test source*"))
         (sidebar (generate-new-buffer " *goblins test sidebar*")))
     (unwind-protect
         (progn
           (with-current-buffer source
             (goblins-status-mode)
             (setq goblins--directory "/tmp/goblins-test"
                   goblins--instance "daemon-a"
                   goblins--subscription "subscription-a"
                   goblins--snapshot
                   (list :instance "daemon-a" :sessions (vconcat ,sessions)
                         :permissions (vector (goblins-test--request "a")))))
           (with-current-buffer sidebar
             (goblins-sidebar-mode)
             (setq goblins--sidebar-source source goblins--directory "/tmp/goblins-test")
             (goblins--sidebar-render)
             ,@body))
       (when (buffer-live-p source)
         (with-current-buffer source (setq goblins--connection nil))
         (kill-buffer source))
       (kill-buffer sidebar))))

(defun goblins-test--row (left right)
  "A folded goblin's line as `goblins-test--sidebar-plain' shows it in a
sidebar of `goblins-sidebar-width' columns: LEFT, then RIGHT ending a column
before the edge."
  (concat left (make-string (- goblins-sidebar-width 1 (string-width left) (string-width right))
                            ?\s)
          right "\n"))

(defun goblins-test--show-all ()
  "Unfold every goblin of the sidebar, for tests about the full blocks."
  (setq goblins--sidebar-view 'all)
  (goblins--sidebar-render))

(defconst goblins-test--raid-sessions
  (list (goblins-test--session "session-a" :cwd "/p/one"
                               :raid '(:id "r1" :name "zeta"))
        (goblins-test--session "session-b" :cwd "/p/two")
        (goblins-test--session "session-c" :cwd "/p/one"
                               :raid '(:id "r1" :name "zeta"))
        (goblins-test--session "session-d" :cwd "/p/two"
                               :raid '(:id "r0" :name "alpha"))
        (goblins-test--session "session-e")))

(defun goblins-test--sidebar-plain ()
  "The sidebar's text, with each blank of a given width drawn as spaces."
  (let ((out nil) (column 0))
    (dotimes (i (- (point-max) (point-min)))
      (let* ((pos (+ (point-min) i))
             (display (get-text-property pos 'display))
             (align (plist-get (cdr-safe display) :align-to))
             ;; The right edge is that of a sidebar of `goblins-sidebar-width'.
             (align (pcase align
                      (`(- right ,n) (- goblins-sidebar-width n))
                      ((pred integerp) align)))
             (width (and (eq (car-safe display) 'space)
                         (integerp (plist-get (cdr display) :width))
                         (plist-get (cdr display) :width)))
             (text (cond (align (make-string (max 0 (- align column)) ?\s))
                         (width (make-string width ?\s))
                         (t (string (char-after pos))))))
        (setq column (if (equal text "\n") 0 (+ column (string-width text))))
        (push text out)))
    (apply #'concat (nreverse out))))

(ert-deftest goblins-sidebar-groups-by-raid-then-directory ()
  (goblins-test--sidebar goblins-test--raid-sessions
    ;; Raids first, then directories; a blank line before each group, and a
    ;; rule between goblins of a group.
    (should (equal (goblins-test--sidebar-plain)
                   ;; A raid in one directory has one heading for both.
                   (concat "▾ ⚔ alpha · /p/two/\n  › session-d\n"
                           "\n▾ ⚔ zeta · /p/one/ !1\n  › session-a\n"
                           "    ! hello (package)\n  › session-c\n"
                           "\n▾ /p/two/\n  › session-b\n"
                           "\n▾ unknown\n  › session-e\n")))))

(ert-deftest goblins-sidebar-shows-the-role-and-the-goblins-message-color ()
  (let ((goblins--goblin-colors (make-hash-table :test #'equal)))
    (goblins-test--sidebar
     (list (goblins-test--session "session-a" :cwd "/p"
                                  :raid '(:id "r1" :name "zeta" :role "reviewer"))
           (goblins-test--session "session-b" :cwd "/p"
                                  :raid '(:id "r1" :name "zeta")
                                  :created_by '(:agent_name "owner")))
     (goblins-test--show-all)
     ;; The role follows the name in parentheses; no role, no parentheses,
     ;; and who created a goblin is not shown.
     (should (equal (goblins-test--sidebar-plain)
                    (concat "▾ ⚔ zeta · /p/ !1\n  › session-a (reviewer)\n    shell\n"
                            "    ! hello (package)\n  › session-b\n    shell\n")))
     ;; The name wears the face the message list gives the same goblin.
     (dolist (id '("session-a" "session-b"))
       (goto-char (point-min))
       (search-forward id)
       (should (equal (get-text-property (match-beginning 0) 'face)
                      (get-text-property 0 'face (goblins--messages-goblin id nil)))))
     (should-not (equal (goblins--goblin-face "session-a")
                        (goblins--goblin-face "session-b"))))))

(ert-deftest goblins-sidebar-shows-each-goblin-as-a-block ()
  (let* ((since (- (* 1000 (float-time)) (* 4 60 1000)))
         (sessions
          (list (goblins-test--session "chief" :cwd "/p" :name "claude"
                                       :agent_state "working" :agent_state_since since
                                       :inbox 2 :shells 2 :execs 1)
                (goblins-test--session "scout" :cwd "/p" :name "codex"
                                       :agent_state "waiting-approval" :agent_state_since since)
                (goblins-test--session "helper" :cwd "/p"
                                       :agent_state "idle" :inbox 1)
                (goblins-test--session "beta" :cwd "/p" :state "starting")
                (goblins-test--session "old" :cwd "/p" :name "claude"
                                       :state "stopped" :exit_code 1))))
    (goblins-test--sidebar sessions
      (setq goblins--sidebar-view 'all)
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :permissions
                         (vector (goblins-test--request-in "x" "chief" "pending" "jq")
                                 (goblins-test--request-in "y" "chief" "denied")
                                 (append '(:kind "docker")
                                         (goblins-test--request-in "z" "scout" "pending"
                                                                   "docker"))))))
      (let ((goblins-sidebar-show-finished t))
        (goblins--sidebar-render)
        ;; The detail lines start under the goblin's name; no rule parts
        ;; the blocks.
        (should (equal (goblins-test--sidebar-plain)
                       (concat "▾ /p/ !2\n  › chief\n    claude\n    ◐ working · 4m\n"
                               "    ! jq (package)\n    ✉ 2 messages\n    ⇄ 2 shells · Tramp connected\n"
                               "  › scout\n    codex\n    ◆ needs approval · 4m\n"
                               "    ! docker\n"
                               "  › helper\n    shell\n    ○ idle\n    ✉ 1 message\n"
                               "  › beta\n    shell\n    ◌ starting\n"
                               "  ✗ old (claude) · exited 1\n")))
        (goto-char (point-min))
        (re-search-forward "working")
        (should (eq (get-text-property (point) 'face) 'goblins-activity-working))
        (should (equal (goblins--sidebar-duration (- (* 1000 (float-time)) 5000)) "<1m"))
        (should (equal (goblins--sidebar-duration (- (* 1000 (float-time)) (* 3 3600 1000)))
                       "3h"))))))

(defun goblins-test--host-job (id session state &rest props)
  "A host command's permission record ID of SESSION in STATE."
  (append props (list :id id :session session :approval (concat "approval-" id)
                      :agent_name session :kind "host-command" :state state
                      :package "docker-tests: nix develop -c just test-all (in /p)"
                      :reason "because")))

(defmacro goblins-test--sidebar-jobs (jobs &rest body)
  "Run BODY in a sidebar of goblins chief (running) and gone (stopped) with JOBS."
  (declare (indent 1))
  `(goblins-test--sidebar (list (goblins-test--session "chief" :cwd "/p")
                                (goblins-test--session "gone" :cwd "/p" :state "stopped"))
     (with-current-buffer source
       (setq goblins--snapshot (plist-put goblins--snapshot :permissions (vconcat ,jobs))))
     (goblins--sidebar-render)
     ,@body))

(ert-deftest goblins-sidebar-lists-running-host-commands-after-the-shells ()
  (let* ((started (- (float-time) 192.5))
         (jobs (list (goblins-test--host-job "p" "chief" "pending" :name "queued"
                                             :started_at nil)
                     (goblins-test--host-job "r1" "chief" "running" :name "docker-tests"
                                             :started_at started)
                     (goblins-test--host-job "r2" "chief" "running" :name "x"
                                             :started_at (- started 100))
                     (goblins-test--host-job "d" "chief" "finished" :name "done"
                                             :started_at started)
                     (goblins-test--host-job "g" "gone" "running" :name "orphan"
                                             :started_at started)))
         (shell (generate-new-buffer " *goblins test shell*")))
    (unwind-protect
        (goblins-test--sidebar-jobs jobs
          (with-current-buffer shell
            (setq goblins--shell-number 1 goblins--directory "/tmp/goblins-test")
            (setq-local ghostel-identity '((session . "chief")))
            (setq-local ghostel--process nil))
          (progn
            (dolist (view '(contents all))
              (setq goblins--sidebar-view view)
              (goblins--sidebar-render)
              (let ((plain (goblins-test--sidebar-plain)))
                ;; The pending request is a permission line above the shells;
                ;; the running lines follow them, oldest first, their ages
                ;; ending a column short of the edge.
                (should (string-match-p (regexp-quote "  ! queued (host command)\n") plain))
                (should (string-suffix-p
                         (concat "  › shell · exited\n"
                                 (goblins-test--row "  ⚠ x" "4m52s")
                                 (goblins-test--row "  ⚠ docker-tests" "3m12s"))
                         plain))
                (should-not (string-match-p "done\\|orphan" plain)))))
          ;; Point stops on a host command, and is restored there.
          (goblins--sidebar-render)
          (goto-char (goblins--sidebar-find '(host-job . "r1")))
          (should (equal (goblins--sidebar-key-at (point)) '(host-job . "r1")))
          (should (equal (goblins--sidebar-goblin-at-point) (cons source "chief")))
          (goblins-sidebar-previous)
          (should (equal (goblins--sidebar-key-at (point)) '(host-job . "r2")))
          (goblins-sidebar-next)
          (should (equal (goblins--sidebar-key-at (point)) '(host-job . "r1")))
          (should (string-match-p "^  ⚠ docker-tests"
                                  (buffer-substring (line-beginning-position)
                                                    (line-end-position)))))
      (kill-buffer shell))))

(ert-deftest goblins-every-default-icon-has-a-file-and-a-text-fallback ()
  (let ((specs (append (mapcar #'symbol-value
                               (apropos-internal "\\`goblins-sidebar-.*-icon\\'" #'custom-variable-p))
                       (mapcar #'cdr goblins-agent-icons))))
    (should (member "swords.svg" (mapcar (lambda (spec) (plist-get spec :svg)) specs)))
    (dolist (spec specs)
      (should (file-readable-p (expand-file-name (plist-get spec :svg) goblins--icons-directory)))
      (should (stringp (plist-get spec :text)))))
  ;; A host command must look like a warning (docs/specs/HOST-JOB-VISIBILITY.org),
  ;; and your own terminals are dim (docs/specs/SANDBOX-TERMINALS.org).
  (should (equal (default-value 'goblins-sidebar-host-command-icon)
                 '(:svg "shield-alert.svg" :color error :text "⚠")))
  (should (eq (plist-get (default-value 'goblins-sidebar-terminal-icon) :color) 'shadow)))

(ert-deftest goblins-sidebar-host-command-icon-can-be-text ()
  (goblins-test--sidebar-jobs (list (goblins-test--host-job "r1" "chief" "running" :name "job"
                                                            :started_at (float-time)))
    (let ((goblins-sidebar-host-command-icon '(:text "!!")))
      (goblins--sidebar-render)
      (should (string-match-p "^  !! job" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-redraws-every-second-only-while-a-host-command-is-shown ()
  (let ((goblins--sidebar-timer nil) (goblins--sidebar-timer-interval nil)
        started cancelled)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (delay repeat _fn) (push (list delay repeat) started) (list 'timer delay)))
              ((symbol-function 'cancel-timer) (lambda (timer) (push timer cancelled))))
      (goblins-test--sidebar-jobs (list (goblins-test--host-job "r1" "chief" "running"
                                                                :name "job" :started_at 1))
        ;; Not shown in a window: the slow rate.
        (goblins--sidebar-schedule)
        (should (equal started '((30 30))))
        (goblins--sidebar-schedule)
        (should (equal started '((30 30))))
        ;; Shown: every second, replacing the slow timer.
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t)))
          (goblins--sidebar-schedule)
          (should (equal (car started) '(1 1)))
          (should (equal cancelled '((timer 30))))
          (goblins--sidebar-schedule)
          (should (= (length started) 2))
          ;; The command ends: back to 30 seconds.
          (with-current-buffer source
            (setq goblins--snapshot (plist-put goblins--snapshot :permissions [])))
          (goblins--sidebar-render)
          (goblins--sidebar-schedule)
          (should (equal (car started) '(30 30)))
          (should (equal cancelled '((timer 1) (timer 30)))))))))

(ert-deftest goblins-sidebar-reschedules-when-a-host-command-comes-into-view ()
  (let ((goblins--sidebar-timer nil) (goblins--sidebar-timer-interval nil) started)
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (delay repeat _fn) (push (list delay repeat) started) (list 'timer delay)))
              ((symbol-function 'cancel-timer) #'ignore))
      (goblins-test--sidebar-jobs (list (goblins-test--host-job "r1" "chief" "running"
                                                                :name "job" :started_at 1))
        (goblins--sidebar-schedule)
        (should (equal started '((30 30))))
        (let ((shown nil))
          (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) shown)))
            ;; Shown later, as a window change reports it.
            (setq shown t)
            (goblins--sidebar-window-changed nil)
            (should (equal (car started) '(1 1)))
            ;; Folding the goblin keeps the line; the interval stays.
            (setq goblins--sidebar-view 'overview)
            (goblins--sidebar-render)
            (should (equal (car started) '(30 30)))
            ;; Unfolding brings it back.
            (setq goblins--sidebar-view 'contents)
            (goblins--sidebar-render)
            (should (equal (car started) '(1 1)))))))))

(ert-deftest goblins-sidebar-ret-follows-a-host-commands-log-and-k-stops-it ()
  (let* ((log (make-temp-file "goblins-test-log"))
         (job (goblins-test--host-job "r1" "chief" "running" :name "job" :started_at (float-time)
                                      :log log))
         shown calls)
    (unwind-protect
        (goblins-test--sidebar-jobs (list job)
          (goto-char (goblins--sidebar-find '(host-job . "r1")))
          ;; The file does not exist yet.
          (delete-file log)
          (let ((err (should-error (goblins-sidebar-dwim) :type 'user-error)))
            (should (equal (cadr err) "No output yet")))
          ;; The output is the job's: nothing in it is acted on.
          (with-temp-file log
            (insert "Content-Type: text/enriched\nText-Width: 70\n\n#!/bin/sh\n<bold>first</bold> é\n\nLocal Variables:\neval: (setq goblins-test--evaluated t)\nEnd:\n"))
          (defvar goblins-test--evaluated nil)
          (setq goblins-test--evaluated nil)
          (cl-letf (((symbol-function 'goblins--display-main)
                     (lambda (buffer) (setq shown buffer))))
            (goblins-sidebar-dwim))
          (should (buffer-live-p shown))
          (with-current-buffer shown
            (should buffer-read-only)
            (should auto-revert-tail-mode)
            (should (eq major-mode 'fundamental-mode))
            (should (string-prefix-p "Content-Type: text/enriched\nText-Width: 70\n\n#!/bin/sh\n<bold>first</bold> é"
                                     (buffer-string)))
            (should-not (bound-and-true-p enriched-mode))
            (should (= (point) (point-max)))
            ;; Reads that follow the file as it grows are not decoded either.
            (with-temp-file log
              (insert-file-contents log)
              (goto-char (point-max))
              (insert "\nContent-Type: text/enriched\n\n<italic>more</italic>\n"))
            (auto-revert-tail-handler (file-attribute-size (file-attributes log)))
            (should (string-suffix-p "Content-Type: text/enriched\n\n<italic>more</italic>\n"
                                     (buffer-string)))
            (should-not (bound-and-true-p enriched-mode)))
          (should-not goblins-test--evaluated)
          ;; K asks for the job, then cancels it by ID.
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (prompt) (push prompt calls) t))
                    ((symbol-function 'goblins--host-call)
                     (lambda (_source method params) (push (list method params) calls))))
            (goblins-sidebar-stop)
            (should (equal (reverse calls)
                           '("Stop host command job? " (host.cancel (:request "r1")))))
            ;; On the goblin, K still stops the goblin.
            (setq calls nil)
            (goto-char (goblins--sidebar-find '(id . "chief")))
            (goblins-sidebar-stop)
            (should (equal (reverse calls)
                           '("Stop chief? " (sessions.stop (:session "chief")))))))
      (when (buffer-live-p shown) (kill-buffer shown))
      (delete-file log))))

(ert-deftest goblins-views-show-the-host-command-name-and-how-long-it-has-run ()
  (let ((record (goblins-test--host-job "r1" "chief" "running" :name "job"
                                        :started_at (- (float-time) 3725.5)
                                        :preview '(:name "job" :command "true" :directory "/p"
                                                   :time_limit "none"
                                                   :description "Runs on the host as you."))))
    (should (equal (goblins--host-duration (- (float-time) 7.5)) "7s"))
    (should (equal (goblins--host-duration (- (float-time) 192.5)) "3m12s"))
    (should (equal (goblins--host-duration (- (float-time) 3725.5)) "1h02m"))
    (should (equal (goblins--host-duration (- (float-time) (+ 86400 7300.5))) "1d02h"))
    (should (equal (goblins--request-state record) "running 1h02m"))
    (should (equal (goblins--request-state '(:state "ready" :kind "package")) "ready"))
    (should (equal (goblins--permission-outcome record) "running 1h02m"))
    (with-temp-buffer
      (goblins--insert-host-command (plist-get record :preview))
      (should (string-match-p "^    Name: +job$" (buffer-string)))
      (should (string-match-p "^    Command: +true$" (buffer-string))))))

(ert-deftest goblins-sidebar-moves-past-a-goblins-details-in-one-step ()
  (goblins-test--sidebar
      (list (goblins-test--session "chief" :cwd "/p" :agent_state "working" :inbox 1)
            (goblins-test--session "scout" :cwd "/p" :agent_state "idle")
            (goblins-test--session "beta" :cwd "/p"))
    (goblins-test--show-all)
    (goto-char (point-min))
    (let ((stops nil))
      (while (progn (push (goblins--sidebar-key-at (point)) stops)
                    (let ((here (point))) (goblins-sidebar-next) (/= here (point)))))
      (should (equal (nreverse stops)
                     '((group dir nil "/p") (id . "chief") (id . "scout") (id . "beta")))))
    (goblins-sidebar-previous)
    (should (equal (get-text-property (point) 'goblins-id) "scout"))
    ;; The selection covers the name with its details, as one line.
    (goblins-sidebar-previous)
    (let ((range (goblins--sidebar-selection)))
      (should (equal (buffer-substring-no-properties (car range) (cdr range))
                     "  › chief\n  \u200bshell\n  \u200b◐ working\n  \u200b✉ 1 message\n")))
    ;; On a detail line, the goblin's commands still apply, and point
    ;; stays with its goblin across renders.
    (forward-line 1)
    (should (equal (goblins--sidebar-goblin-at-point) (cons source "chief")))
    (should (equal (goblins--sidebar-selection) (progn (forward-line -1)
                                                       (prog1 (goblins--sidebar-selection)
                                                         (forward-line 1)))))
    (goblins--sidebar-render)
    (should (equal (get-text-property (point) 'goblins-id) "chief"))))

(ert-deftest goblins-sidebar-navigates-and-folds ()
  (goblins-test--sidebar goblins-test--raid-sessions
    (should buffer-read-only)
    (goto-char (point-min))
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r0")))
    (goblins-sidebar-next)
    (should (equal (get-text-property (point) 'goblins-id) "session-d"))
    (goblins-sidebar-next)
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r1")))
    (goblins-sidebar-previous)
    (goblins-sidebar-previous)
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r0")))
    (should (eq (key-binding (kbd "j")) #'goblins-sidebar-next))
    (should (eq (key-binding (kbd "k")) #'goblins-sidebar-previous))
    (should (eq (key-binding (kbd "p")) #'goblins-sidebar-permissions))
    (should (eq (key-binding (kbd "RET")) #'goblins-sidebar-dwim))
    (goblins-sidebar-fold)
    (should-not (string-match-p "session-d" (buffer-string)))
    (should (string-match-p "▸ ⚔ alpha" (buffer-string)))
    ;; Folds survive re-renders, and point stays on the same line.
    (goblins--sidebar-render)
    (should-not (string-match-p "session-d" (buffer-string)))
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r0")))))

(ert-deftest goblins-sidebar-dwim-shows-the-terminal-in-the-main-window ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p"))
    (let* ((terminal (generate-new-buffer " *goblins test terminal*"))
           (goblins--terminal-buffers (make-hash-table :test #'equal))
           (shown nil))
      (unwind-protect
          (progn
            (puthash (list "/tmp/goblins-test" "daemon-a" "session-a") terminal
                     goblins--terminal-buffers)
            (goblins-sidebar-next)
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (buffer &rest _) (setq shown buffer))))
              (goblins-sidebar-next)
              (should (equal (get-text-property (point) 'goblins-id) "session-a"))
              (goblins-sidebar-dwim))
            (should (eq shown terminal)))
        (kill-buffer terminal)))))

(ert-deftest goblins-sidebar-marks-selected-and-active-lines-apart ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p")
                               (goblins-test--session "session-b" :cwd "/p"
                                                      :agent_state "idle"))
    (goblins-test--show-all)
    (let ((terminal (generate-new-buffer " *goblins test terminal*")))
      (unwind-protect
          (save-window-excursion
            (rename-buffer goblins--sidebar-buffer-name)
            (with-current-buffer terminal
              (setq-local goblins--session-key '("/tmp/goblins-test" "daemon-a" "session-b")))
            (set-window-buffer (selected-window) terminal)
            (cl-letf (((symbol-function 'goblins--main-window) #'selected-window))
              (goblins--sidebar-update-active))
            ;; No cursor, Evil's included: the line at point is highlighted.
            (should-not cursor-type)
            (should (equal (buffer-local-value 'evil-motion-state-cursor (current-buffer)) '(nil)))
            (should (eq hl-line-face 'goblins-sidebar-selected))
            ;; Only while the sidebar's window is selected.
            (goblins--sidebar-highlight-selection)
            (should-not (overlayp hl-line-overlay))
            (set-window-buffer (selected-window) (current-buffer))
            (goblins--sidebar-highlight-selection)
            (should (overlayp hl-line-overlay))
            (set-window-buffer (selected-window) terminal)
            (let* ((pos (goblins--sidebar-find '(id . "session-b")))
                   (overlays (overlays-at pos))
                   (block (cl-find 'goblins-sidebar-active overlays
                                   :key (lambda (o) (overlay-get o 'face)))))
              ;; The goblin's whole block, with a bar on each of its lines two
              ;; columns before the text, under the selection's highlight.
              (should block)
              (should (equal (buffer-substring-no-properties (overlay-start block)
                                                             (overlay-end block))
                             "  › session-b\n  \u200bshell\n  \u200b○ idle\n"))
              (should (< (overlay-get block 'priority) hl-line-overlay-priority))
              (let ((bars (cl-remove-if-not (lambda (o) (equal (overlay-get o 'display) "▌"))
                                            (overlays-in (overlay-start block)
                                                         (overlay-end block)))))
                (should (= (length bars) 3))
                (should (equal (mapcar (lambda (o) (- (overlay-start o)
                                                      (save-excursion
                                                        (goto-char (overlay-start o))
                                                        (line-beginning-position))))
                                       bars)
                               '(0 0 0))))
              ;; A GUI draws strips half a column wide instead, the goblin's
              ;; outside a shown shell's with a gap between, and the text keeps
              ;; its column.
              (cl-letf (((symbol-function 'display-graphic-p) #'always))
                (let ((bars (goblins--sidebar-bar pos t t)))
                  (unwind-protect
                      (let ((strips (overlay-get (car bars) 'before-string)))
                        (should (equal (mapcar (lambda (i) (get-text-property i 'display strips))
                                               '(0 1 2))
                                       '((space :width 0.5) (space :width 0.25)
                                         (space :width 0.5))))
                        (should (get-text-property 0 'face strips))
                        (should (eq (get-text-property 1 'face strips) 'default))
                        (should (equal (mapcar (lambda (o) (overlay-get o 'display)) bars)
                                       '((space :align-to 1)))))
                    (mapc #'delete-overlay bars)))))
            ;; Neither highlight reaches the bar's column or left of it.
            (let ((pos (goblins--sidebar-find '(id . "session-b"))))
              (let ((masks (cl-remove-if-not (lambda (o) (overlay-get o 'goblins-margin))
                                             (overlays-at pos))))
                (should (equal (mapcar (lambda (o) (overlay-get o 'face)) masks) '(default)))
                (should (> (overlay-get (car masks) 'priority) hl-line-overlay-priority)))
              (should-not (cl-some (lambda (o) (overlay-get o 'goblins-margin))
                                   (overlays-at (1+ pos)))))
            (should-not (cl-remove-if (lambda (o) (overlay-get o 'goblins-margin))
                                      (overlays-at (goblins--sidebar-find '(id . "session-a"))))))
        (kill-buffer terminal)))))

(ert-deftest goblins-sidebar-bars-mark-shown-and-attached-goblins ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p")
                               (goblins-test--session "session-b" :cwd "/p")
                               (goblins-test--session "session-c" :cwd "/p"))
    (let ((shown (generate-new-buffer " *goblins test terminal b*"))
          (hidden (generate-new-buffer " *goblins test terminal a*"))
          (goblins--terminal-buffers (make-hash-table :test #'equal)))
      (unwind-protect
          (save-window-excursion
            (rename-buffer goblins--sidebar-buffer-name)
            (puthash '("/tmp/goblins-test" "daemon-a" "session-a") hidden
                     goblins--terminal-buffers)
            (with-current-buffer shown
              (setq-local goblins--session-key '("/tmp/goblins-test" "daemon-a" "session-b")))
            (puthash '("/tmp/goblins-test" "daemon-a" "session-b") shown
                     goblins--terminal-buffers)
            (set-window-buffer (selected-window) shown)
            (goblins--sidebar-update-active)
            (let ((bar (lambda (id)
                         (let ((pos (goblins--sidebar-find (cons 'id id))))
                           (cl-some (lambda (o) (and (overlay-get o 'display)
                                                     (get-text-property 0 'face (overlay-get o 'display))))
                                    (overlays-in pos (1+ pos)))))))
              ;; Blue while shown, grey while only its buffer exists, none
              ;; without one.
              (should (eq (funcall bar "session-b") 'goblins-sidebar-bar-shown))
              (should (eq (funcall bar "session-a") 'goblins-sidebar-bar-attached))
              (should-not (funcall bar "session-c"))))
        (kill-buffer shown)
        (kill-buffer hidden)))))

(ert-deftest goblins-workspace-switch-function-is-pluggable ()
  (let (calls)
    (cl-letf (((symbol-function 'goblins--status-buffer)
               (lambda (&optional _) (current-buffer)))
              ((symbol-function 'goblins--sidebar-window) (lambda () nil))
              ((symbol-function 'goblins--sidebar-buffer) (lambda (_) (current-buffer)))
              ((symbol-function 'goblins-refresh) #'ignore)
              ((symbol-function 'display-buffer-in-side-window) (lambda (&rest _) (selected-window)))
              ((symbol-function 'set-window-dedicated-p) #'ignore))
      (let ((goblins-workspace-switch-or-create-function
             (lambda (name) (push name calls))))
        (save-window-excursion
          (goblins-workspace)
          (goblins-test--leave-workspace-windows))
        (should (equal calls '("*goblins*")))))))

(ert-deftest goblins-workspace-default-switch-saves-and-restores-windows ()
  (save-window-excursion
    (delete-other-windows)
    (split-window)
    (should (= (length (window-list)) 2))
    (goblins-workspace-default-switch "goblins")
    (should (= (length (window-list)) 1))
    (goblins-workspace-default-quit)
    (should (= (length (window-list)) 2))
    (should-not (frame-parameter nil 'goblins-workspace-saved-config))))

(defmacro goblins-test--workspace (sessions &rest body)
  "Run BODY in a workspace: the test sidebar in a left side window over SESSIONS.
In BODY, (terminal ID) is a fake agent terminal for session ID."
  (declare (indent 1))
  `(goblins-test--sidebar ,sessions
     (let ((goblins--remembered-buffers (make-hash-table :test #'equal))
           (goblins--sidebar-hidden nil)
           (goblins--terminal-buffers (make-hash-table :test #'equal))
           (goblins--last-goblin nil)
           (goblins--previous-goblin nil)
           (terminals nil))
       (save-window-excursion
         (delete-other-windows)
         (rename-buffer goblins--sidebar-buffer-name)
         ;; Goblins finds a server's status buffer by this name.
         (with-current-buffer source (rename-buffer "*Goblins: /tmp/goblins-test*"))
         (let ((goblins-sidebar-width 20)) (goblins--show sidebar 'sidebar))
         (cl-flet ((terminal (id)
                     (or (alist-get id terminals nil nil #'equal)
                         (let ((buffer (generate-new-buffer (format " *agent %s*" id))))
                           (with-current-buffer buffer
                             (setq-local goblins--session-key
                                         (list "/tmp/goblins-test" "daemon-a" id)))
                           (puthash (list "/tmp/goblins-test" "daemon-a" id) buffer
                                    goblins--terminal-buffers)
                           (push (cons id buffer) terminals)
                           buffer))))
           (unwind-protect (progn ,@body)
             (goblins-test--leave-workspace-windows)
             (mapc (lambda (e) (kill-buffer (cdr e))) terminals)))))))

(defun goblins-test--leave-workspace-windows ()
  "Make every window ordinary again; restoring the window configuration
keeps the parameters of windows that live on."
  (dolist (window (window-list nil 'no-minibuf))
    (goblins--release-window window)
    (set-window-parameter window 'goblins-workspace nil)))

(defun goblins-test--layout ()
  "The buffers beside the sidebar, left to right, then top to bottom."
  (mapcar #'window-buffer
          (sort (goblins--main-windows)
                (lambda (a b) (or (< (window-left-column a) (window-left-column b))
                                  (and (= (window-left-column a) (window-left-column b))
                                       (< (window-top-line a) (window-top-line b))))))))

(ert-deftest goblins-workspace-saves-each-goblins-windows ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let ((dired-a (generate-new-buffer " *dired a*"))
          (notes (generate-new-buffer " *notes*"))
          (scratch (generate-new-buffer " *scratch test*"))
          (view (generate-new-buffer " *view*"))
          (split-width-threshold 20))
      (with-current-buffer view (goblins-info-mode))
      (unwind-protect
          (progn
            ;; Without an agent terminal, the status buffer, alone.
            (goblins--workspace-restore source)
            (should (equal (goblins-test--layout) (list source)))
            ;; The first agent replaces it.
            (goblins--display-new-agent (terminal "session-a"))
            (setq goblins--last-goblin '("/tmp/goblins-test" . "session-a"))
            (should (equal (goblins-test--layout) (list (terminal "session-a"))))
            ;; What Goblins opens goes right of the agent.
            (goblins-select-goblin source "session-a" dired-a)
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired-a)))
            (should (eq (window-buffer) dired-a))
            ;; So does what you show and split there yourself.
            (switch-to-buffer scratch)
            (set-window-buffer (split-window nil nil 'below) notes)
            (should (equal (goblins-test--layout) (list (terminal "session-a") scratch notes)))
            ;; Another goblin with nothing saved: its agent alone.
            (terminal "session-b")
            (goblins-select-goblin source "session-b")
            (should (equal (goblins-test--layout) (list (terminal "session-b"))))
            ;; Back again: everything you left, the agent selected.
            (goblins-select-goblin source "session-a")
            (should (equal (goblins-test--layout) (list (terminal "session-a") scratch notes)))
            (let ((right (mapcar (lambda (b) (get-buffer-window b)) (list scratch notes))))
              (should (> (window-left-column (car right))
                         (window-left-column (goblins--agent-window))))
              (should (= (window-left-column (car right)) (window-left-column (cadr right)))))
            (should (eq (window-buffer) (terminal "session-a")))
            ;; The agent window is the agent's.
            (should-error (switch-to-buffer scratch nil t))
            (should-error (delete-window (goblins--agent-window)) :type 'user-error)
            (select-window (get-buffer-window notes))
            (delete-other-windows)
            (should (equal (goblins-test--layout) (list (terminal "session-a") notes)))
            ;; A view is never saved: leaving the goblin keeps what it replaced,
            ;; and q puts that back too.
            (goblins--display-main view)
            (should (equal (goblins-test--layout) (list (terminal "session-a") view)))
            (goblins-select-goblin source "session-b")
            (goblins-select-goblin source "session-a")
            (should (equal (goblins-test--layout) (list (terminal "session-a") notes)))
            (goblins--display-main view)
            (quit-window)
            (should (equal (goblins-test--layout) (list (terminal "session-a") notes)))
            ;; A saved window whose buffer was killed is dropped.
            (goblins-select-goblin source "session-b")
            (kill-buffer notes)
            (goblins-select-goblin source "session-a")
            (should (equal (goblins-test--layout) (list (terminal "session-a"))))
            ;; Re-entering the workspace shows the goblin selected last, as
            ;; left: `goblins-workspace' saves, then restores.
            (goblins-select-goblin source "session-b" dired-a)
            (goblins--remember-buffers)
            (delete-other-windows (goblins--agent-window))
            (goblins--workspace-restore source)
            (should (equal (goblins-test--layout) (list (terminal "session-b") dired-a))))
        (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b)))
              (list dired-a notes scratch view))))))

(ert-deftest goblins-workspace-splits-the-agent-window-to-the-right ()
  "Splitting the agent window off to the left, as Evil's `:vsplit' does, or
above puts the new window right of or below it; outside the workspace a
split goes where asked."
  (goblins-test--workspace (list (goblins-test--session "session-a"))
    (let ((file (generate-new-buffer " *file*")))
      (unwind-protect
          (let ((agent (progn (goblins--display-new-agent (terminal "session-a"))
                              (goblins--agent-window))))
            ;; Like `evil-window-vsplit': split off to the left and select it.
            (select-window (split-window agent nil 'left))
            (should (> (window-left-column (selected-window)) (window-left-column agent)))
            (switch-to-buffer file)
            (should (equal (goblins-test--layout) (list (terminal "session-a") file)))
            (delete-window)
            (should (> (window-top-line (split-window agent nil 'above))
                       (window-top-line agent)))
            (delete-other-windows agent)
            (let ((goblins-workspace-quit-function #'ignore))
              (goblins-workspace-quit))
            (should (< (window-left-column (split-window agent nil 'left))
                       (window-left-column agent))))
        (kill-buffer file)))))

(ert-deftest goblins-display-agent-function-shows-agents-outside-the-workspace ()
  (let ((agent (generate-new-buffer " *agent*"))
        (external (generate-new-buffer " *external agent*"))
        (file (generate-new-buffer " *file*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer file)
          (let ((right (split-window nil nil 'right)))
            ;; By default an agent opens in another window...
            (select-window right)
            (goblins--display-new-agent agent)
            (should-not (eq (selected-window) right))
            (should (eq (window-buffer right) file))
            ;; ...and with `pop-to-buffer-same-window' in the selected one.
            (let ((goblins-display-agent-function #'pop-to-buffer-same-window))
              (select-window right)
              (goblins--display-new-agent agent)
              (should (eq (selected-window) right))
              (should (eq (window-buffer right) agent))
              (goblins-select-external external)
              (should (eq (selected-window) right))
              (should (eq (window-buffer right) external)))))
      (mapc #'kill-buffer (list agent external file)))))

(ert-deftest goblins-workspace-leaves-other-packages-side-windows-alone ()
  "A side window of another package stays when switching; an ordinary window
belongs to the goblin."
  (goblins-test--workspace (list (goblins-test--session "session-a")
                                 (goblins-test--session "session-b"))
    (let ((file (generate-new-buffer " *file*"))
          (messages (generate-new-buffer " *messages*"))
          (split-width-threshold 20))
      (unwind-protect
          (progn
            (mapc #'terminal '("session-a" "session-b"))
            (goblins-select-goblin source "session-a")
            (let ((side (display-buffer-in-side-window messages '((side . bottom) (slot . 5)))))
              (set-window-buffer (split-window (goblins--agent-window)) file)
              (goblins-select-goblin source "session-b")
              (should (equal (goblins-test--layout) (list (terminal "session-b"))))
              (should (eq (window-buffer side) messages))
              (goblins-workspace-refresh)
              (should (eq (window-buffer side) messages))
              (goblins-select-goblin source "session-a")
              (should (equal (goblins-test--layout) (list (terminal "session-a") file)))
              (should (eq (window-buffer side) messages))))
        (mapc #'kill-buffer (list file messages))))))

(ert-deftest goblins-workspace-splits-by-the-split-thresholds ()
  (goblins-test--workspace (list (goblins-test--session "session-a")
                                 (goblins-test--session "session-b")
                                 (goblins-test--session "session-c"))
    (let ((dired (generate-new-buffer " *dired*"))
          (side-by-side (lambda ()
                          (let ((windows (goblins--main-windows)))
                            (/= (window-left-column (car windows))
                                (window-left-column (cadr windows)))))))
      (unwind-protect
          (progn
            (mapc #'terminal '("session-a" "session-b" "session-c"))
            ;; Wide enough: right of the agent.
            (let ((split-width-threshold 20))
              (goblins-select-goblin source "session-a" dired))
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired)))
            (should (funcall side-by-side))
            ;; Too narrow: below it.
            (let ((split-width-threshold 1000) (split-height-threshold 10))
              (goblins-select-goblin source "session-b" dired))
            (should (equal (goblins-test--layout) (list (terminal "session-b") dired)))
            (should-not (funcall side-by-side))
            ;; Too small for two windows: the buffer asked for wins.
            (let ((split-width-threshold 1000) (window-min-height 100))
              (goblins-select-goblin source "session-c" dired))
            (should (equal (goblins-test--layout) (list dired)))
            ;; Restored buffers go where they fit now.
            (let ((split-width-threshold 1000))
              (goblins-select-goblin source "session-a"))
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired)))
            (should-not (funcall side-by-side)))
        (kill-buffer dired)))))

(ert-deftest goblins-views-quit-with-q ()
  (dolist (mode '(goblins-info-mode goblins-permissions-mode goblins-raid-mode))
    (with-temp-buffer
      (funcall mode)
      (should (eq (key-binding "q") #'quit-window)))))

(ert-deftest goblins-request-popup-follows-the-selected-goblin ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let ((popup (lambda () (get-buffer-window goblins--popup-buffer-name)))
          decided)
      (terminal "session-a")
      (terminal "session-b")
      ;; Selecting a waiting goblin pops up its request, without the focus.
      (goblins-select-goblin source "session-a")
      (should (funcall popup))
      (should (eq (window-buffer) (terminal "session-a")))
      (should (equal (goblins-test--layout) (list (terminal "session-a"))))
      (with-current-buffer goblins--popup-buffer-name
        (should (string-match-p "session-a asks for hello" (buffer-string)))
        (should (string-match-p "Reason: +Try a live grant" (buffer-string)))
        ;; a decides the request shown.
        (cl-letf (((symbol-function 'goblins--decide-record)
                   (lambda (record approved &optional _shown) (setq decided (list (plist-get record :id) approved)))))
          (goblins-request-popup-accept))
        (should (equal decided '("a" t))))
      ;; A goblin with nothing waiting closes it.
      (goblins-select-goblin source "session-b")
      (should-not (funcall popup))
      ;; A request of the selected goblin pops up; another goblin's doesn't.
      (with-current-buffer source
        (goblins--popup-on-request (list :session "session-a")))
      (should-not (funcall popup))
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :permissions
                         (vector (goblins-test--request "a")
                                 (plist-put (goblins-test--request "b") :session "session-b"))))
        (goblins--popup-on-request (list :session "session-b")))
      (should (funcall popup))
      ;; Once nothing is waiting, it closes by itself.
      (with-current-buffer source
        (setq goblins--snapshot (plist-put goblins--snapshot :permissions
                                           (vector (goblins-test--request "a"))))
        (goblins--views-after-snapshot))
      (should-not (funcall popup))
      ;; Off: never.
      (let ((goblins-request-popups nil))
        (goblins-select-goblin source "session-a")
        (should-not (funcall popup))))))

(ert-deftest goblins-editor-files-wait-for-approval-before-requests ()
  (require 'server)
  (goblins-test--workspace (list (goblins-test--session "session-a" :agent_name "gribble"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (goblins--pending-edits nil)
          (client (start-process "goblins-test-client" nil "sleep" "60"))
          ;; As the server passes them: the last file first.
          (files '(("/goblins:gribble:/x" . nil) ("/goblins:gribble:/tmp/msg" . (3 . nil))))
          (popup (lambda () (and (get-buffer-window goblins--popup-buffer-name)
                                 (with-current-buffer goblins--popup-buffer-name
                                   (buffer-string)))))
          executed refused)
      (cl-letf (((symbol-function 'server-send-string)
                 (lambda (_proc string) (push string refused)))
                ((symbol-function 'server-delete-client) #'ignore))
        (unwind-protect
            (let ((execute (lambda (&rest args) (push args executed))))
              (terminal "session-a")
              ;; The selected goblin's request shows until an edit arrives.
              (goblins-select-goblin source "session-a")
              (should (string-match-p "asks for hello" (funcall popup)))
              ;; Asked: nothing opens; the edit takes over the popup.
              (goblins-tramp--server-execute execute client files nil)
              (should-not executed)
              (should (string-match-p "gribble wants to open in Emacs\n +/tmp/msg:3\n +/x"
                                      (funcall popup)))
              (with-current-buffer goblins--popup-buffer-name
                (goblins-request-popup-accept))
              (should (equal executed (list (list client files nil))))
              ;; Settled: back to the goblin's request.
              (should (string-match-p "asks for hello" (funcall popup)))
              ;; Refused: emacsclient fails with an explanation.
              (goblins-tramp--server-execute execute client files nil)
              (with-current-buffer goblins--popup-buffer-name
                (goblins-request-popup-deny))
              (should (string-match-p "\\`-error .*refused" (car refused)))
              (should (= (length executed) 1))
              ;; A requester that went away is dropped.
              (let ((gone (start-process "goblins-test-gone" nil "true")))
                (goblins-tramp--server-execute execute gone files nil)
                (goblins-test--wait (lambda () (not (process-live-p gone))))
                (should-not (goblins--live-edits)))
              ;; Policies, and other emacsclient files, don't ask.
              (setq refused nil)
              (let ((goblins-editor-approval 'deny))
                (goblins-tramp--server-execute execute client files nil))
              (should refused)
              (let ((goblins-editor-approval 'approve))
                (goblins-tramp--server-execute execute client files nil))
              (goblins-tramp--server-execute execute client '(("/tmp/local" . nil)) nil)
              (should (= (length executed) 3))
              (should-not goblins--pending-edits))
          (delete-process client))))))

;; The sizes and types are faked: a test Emacs has no goblin to look in.
(defmacro goblins-test--editor (files &rest body)
  "Run BODY in a workspace with session-a, called gribble, selected.
FILES maps paths in goblins to (MODES . SIZE), or `error' for a failed lookup;
others do not exist, and /locked/ cannot be searched.  In BODY, (edit HOST
PATH...) asks to open files as emacsclient does, (opened HOST PATH) is the
buffer of an open file, and (asked) says whether the popup asks about files; it
then drops the question."
  (declare (indent 1))
  `(goblins-test--workspace (list (goblins-test--session "session-a" :agent_name "gribble")
                                  (goblins-test--session "session-b" :agent_name "snaga"))
     (let* ((goblins--pins (make-hash-table :test #'equal))
            (goblins--pending-edits nil)
            (goblins-editor-approval (default-value 'goblins-editor-approval))
            (split-width-threshold 20)
            (attributes (symbol-function 'file-attributes))
            (truename (symbol-function 'file-truename))
            (exists (symbol-function 'file-exists-p))
            (executable (symbol-function 'file-executable-p))
            (find (symbol-function 'find-file-noselect))
            clients buffers)
       (goblins-pin-host "gribble" "/tmp/goblins-test" "daemon-a" "session-a")
       (goblins-pin-host "snaga" "/tmp/goblins-test" "daemon-a" "session-b")
       ;; Another server's goblin, whose session ID is the same.
       (goblins-pin-host "other" "/tmp/other-server" "daemon-b" "session-a")
       (cl-letf (((symbol-function 'file-truename)
                  (lambda (name &rest args)
                    (if (goblins-tramp-file-p name) name (apply truename name args))))
                 ((symbol-function 'file-attributes)
                  (lambda (name &rest args)
                    (if (not (goblins-tramp-file-p name)) (apply attributes name args)
                      (pcase (alist-get (tramp-file-local-name name) ,files nil nil #'equal)
                        ('error (error "Connection lost"))
                        (`(,modes . ,size) (list nil 1 0 0 nil nil nil size modes nil 1 1))))))
                 ((symbol-function 'file-exists-p)
                  (lambda (name)
                    (if (not (goblins-tramp-file-p name)) (funcall exists name)
                      (member (tramp-file-local-name name) '("/" "/locked/")))))
                 ((symbol-function 'file-executable-p)
                  (lambda (name)
                    (if (not (goblins-tramp-file-p name)) (funcall executable name)
                      (equal (tramp-file-local-name name) "/"))))
                 ((symbol-function 'find-file-noselect)
                  (lambda (name &rest args)
                    (if (not (goblins-tramp-file-p name)) (apply find name args)
                      (or (alist-get name buffers nil nil #'equal)
                          (let ((buffer (generate-new-buffer " *goblin file*")))
                            (with-current-buffer buffer
                              (insert "one\ntwo\nthree\n")
                              (setq default-directory (file-name-directory name)))
                            (push (cons name buffer) buffers)
                            buffer))))))
         (cl-flet ((edit (host &rest paths)
                     (push (start-process "goblins-test-client" nil "sleep" "60") clients)
                     (server-execute (car clients)
                                     ;; The server passes the last file first.
                                     (reverse (mapcar (lambda (path)
                                                        (cons (format "/goblins:%s:%s" host path) '(2 . 0)))
                                                      paths))
                                     nil nil nil nil nil nil))
                   (opened (host path)
                     (alist-get (format "/goblins:%s:%s" host path) buffers nil nil #'equal))
                   (asked ()
                     (prog1 (and goblins--pending-edits
                                 (get-buffer-window goblins--popup-buffer-name) t)
                       (setq goblins--pending-edits nil)
                       (goblins--popup-edits-changed))))
           (unwind-protect
               (progn
                 (mapc #'terminal '("session-a" "session-b"))
                 (goblins-select-goblin source "session-a")
                 ,@body)
             (mapc (lambda (entry) (kill-buffer (cdr entry))) buffers)
             (mapc #'delete-process clients)))))))

(ert-deftest goblins-editor-opens-small-files-of-the-selected-goblin-unasked ()
  (require 'server)
  (goblins-test--editor '(("/msg" "-rw-r--r--" . 10))
    ;; A small file and a new one: the first shows, and typing still goes to
    ;; the agent.  The client waits for both.
    (edit "gribble" "/msg" "/new")
    (should-not (asked))
    (should (opened "gribble" "/new"))
    (should (eq (window-buffer) (terminal "session-a")))
    (should (equal (goblins-test--layout)
                   (list (terminal "session-a") (opened "gribble" "/msg"))))
    (should (= (with-current-buffer (opened "gribble" "/msg")
                 (line-number-at-pos (window-point (get-buffer-window))))
               2))
    (should (process-live-p (car clients)))
    ;; From that file: it stays in the selected window, where you type.
    (select-window (get-buffer-window (opened "gribble" "/msg")))
    (edit "gribble" "/second")
    (should-not (asked))
    (should (eq (window-buffer) (opened "gribble" "/msg")))
    (should (get-buffer-window (opened "gribble" "/second")))
    ;; Also while you search, when the server alone would show nothing.
    (with-current-buffer (window-buffer)
      (setq-local isearch-mode t)
      (edit "gribble" "/third"))
    (should (get-buffer-window (opened "gribble" "/third")))
    (should (eq (window-buffer) (opened "gribble" "/msg")))))

(ert-deftest goblins-editor-asks-about-other-files ()
  (require 'server)
  (goblins-test--editor '(("/small" "-rw-r--r--" . 99) ("/limit" "-rw-r--r--" . 100)
                          ("/dir" "drwxr-xr-x" . 10) ("/pipe" "prw-r--r--" . 0)
                          ("/lost" . error))
    (let ((goblins-editor-approval-max-size 100))
      (dolist (path '("/limit" "/dir" "/pipe" "/lost" "/locked/file"))
        (ert-info (path :prefix "with ")
          ;; One question for the whole request.
          (edit "gribble" "/small" path)
          (should (asked))))
      (dolist (host '("snaga" "other"))
        (ert-info (host :prefix "from ")
          (edit host "/small")
          (should (asked))))
      (let ((goblins-editor-approval 'ask))
        (edit "gribble" "/small")
        (should (asked)))
      ;; Outside the workspace.
      (goblins-test--leave-workspace-windows)
      (delete-window (get-buffer-window goblins--sidebar-buffer-name))
      (edit "gribble" "/small")
      (should (asked))
      (should-not buffers))))

(ert-deftest goblins-workspace-without-a-last-goblin-shows-the-latest-terminal ()
  (goblins-test--workspace (list (goblins-test--session "session-a")
                                 (goblins-test--session "session-b"))
    (let ((older (terminal "session-a"))
          (newer (terminal "session-b")))
      (bury-buffer older)
      (switch-to-buffer newer)
      (goblins--workspace-restore source)
      (should (equal (goblins-test--layout) (list newer))))))

(ert-deftest goblins-sidebar-toggle-hides-it-and-keeps-the-workspace ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let ((dired (generate-new-buffer " *dired*"))
          (split-width-threshold 20)
          (sidebar-window (lambda () (get-buffer-window goblins--sidebar-buffer-name))))
      (unwind-protect
          (progn
            (terminal "session-a")
            (terminal "session-b")
            (goblins-select-goblin source "session-a" dired)
            ;; Shown but not selected: hide it.
            (goblins-sidebar-toggle)
            (should-not (funcall sidebar-window))
            (should (eq (window-buffer) dired))
            ;; Still the workspace: buffers go beside the agent, and each
            ;; goblin keeps its windows.
            (should (goblins--in-workspace-p))
            (goblins-select-goblin source "session-b")
            (should (equal (goblins-test--layout) (list (terminal "session-b"))))
            (goblins-select-goblin source "session-a")
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired)))
            ;; Hidden: show it, selected.
            (goblins-sidebar-toggle)
            (should (eq (selected-window) (funcall sidebar-window)))
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired)))
            ;; Selected: hide it, and select the agent.
            (goblins-sidebar-toggle)
            (should-not (funcall sidebar-window))
            (should (eq (window-buffer) (terminal "session-a")))
            ;; Another tab's windows are not the workspace.
            (goblins-test--leave-workspace-windows)
            (should-not (goblins--in-workspace-p)))
        (kill-buffer dired)))))

(ert-deftest goblins-workspace-entry-points-select-the-sidebar ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let* ((sidebar-window (lambda () (get-buffer-window goblins--sidebar-buffer-name)))
           (leave (lambda ()
                    (goblins-test--leave-workspace-windows)
                    (when (funcall sidebar-window) (delete-window (funcall sidebar-window)))
                    (set-frame-parameter nil 'goblins-workspace-saved-config nil))))
      (terminal "session-a")
      (terminal "session-b")
      (setq goblins--last-goblin '("/tmp/goblins-test" . "session-a"))
      (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) source))
                ((symbol-function 'goblins-refresh) #'ignore))
        (unwind-protect
            (progn
              ;; Opening the workspace selects the sidebar, beside the goblin
              ;; selected last.
              (funcall leave)
              (should-not (goblins--in-workspace-p))
              (goblins-workspace)
              (should (eq (selected-window) (funcall sidebar-window)))
              (should (equal (goblins-test--layout) (list (terminal "session-a"))))
              ;; dwim elsewhere selects it, showing it if hidden.
              (select-window (goblins--agent-window))
              (goblins-sidebar-dwim)
              (should (eq (selected-window) (funcall sidebar-window)))
              (goblins-sidebar-toggle)
              (should-not (funcall sidebar-window))
              (goblins-sidebar-dwim)
              (should (eq (selected-window) (funcall sidebar-window)))
              ;; In the workspace, goblins-workspace opens the menu instead.
              (select-window (goblins--agent-window))
              (let ((menu nil))
                (cl-letf (((symbol-function 'goblins-workspace-menu) (lambda () (setq menu t))))
                  (goblins-workspace))
                (should menu))
              (should (eq (window-buffer) (terminal "session-a")))
              ;; Showing a goblin in the workspace selects its agent, and opens
              ;; the workspace when needed.
              (goblins-show-in-workspace source "session-b")
              (should (eq (window-buffer) (terminal "session-b")))
              (funcall leave)
              (delete-other-windows)
              (goblins-show-in-workspace source "session-a")
              (should (funcall sidebar-window))
              (should (equal (goblins-test--layout) (list (terminal "session-a"))))
              (should (eq (window-buffer) (terminal "session-a"))))
          (set-frame-parameter nil 'goblins-workspace-saved-config nil))))))

(ert-deftest goblins-workspace-moves-between-windows-and-goblins ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p")
                                 (goblins-test--session "session-c" :cwd "/q")
                                 (goblins-test--session "session-d" :cwd "/q" :state "stopped"))
    (let ((dired (generate-new-buffer " *dired*"))
          (notes (generate-new-buffer " *notes*"))
          (split-width-threshold 20)
          (shown (lambda () (cdr goblins--last-goblin)))
          (goblins-request-popups nil))
      (unwind-protect
          (progn
            (dolist (id '("session-a" "session-b" "session-c")) (terminal id))
            (with-current-buffer source
              (setq goblins--snapshot
                    (plist-put goblins--snapshot :permissions
                               (vector (goblins-test--request-in "x" "session-a" "pending")
                                       (goblins-test--request-in "y" "session-c" "pending")))))
            (goblins--sidebar-render)
            (goblins-select-goblin source "session-a" dired)
            (set-window-buffer (split-window (selected-window) nil 'below) notes)
            ;; Windows: the agent, then those beside it in turn.
            (goblins-workspace-select-agent)
            (should (eq (window-buffer) (terminal "session-a")))
            (goblins-workspace-select-right)
            (should (eq (window-buffer) dired))
            (goblins-workspace-select-right)
            (should (eq (window-buffer) notes))
            (goblins-workspace-select-right)
            (should (eq (window-buffer) dired))
            (goblins-workspace-select-sidebar)
            (should (eq (window-buffer) sidebar))
            ;; Goblins in sidebar order, wrapping, never a stopped one; the
            ;; sidebar's selection follows.
            (goblins-workspace-next-goblin)
            (should (equal (funcall shown) "session-b"))
            (should (eq (window-buffer) (terminal "session-b")))
            (should (equal (with-current-buffer sidebar (get-text-property (point) 'goblins-id))
                           "session-b"))
            (goblins-workspace-next-goblin)
            (should (equal (funcall shown) "session-c"))
            (goblins-workspace-next-goblin)
            (should (equal (funcall shown) "session-a"))
            (should (equal (goblins-test--layout) (list (terminal "session-a") dired notes)))
            (goblins-workspace-previous-goblin)
            (should (equal (funcall shown) "session-c"))
            ;; The goblin selected before, back and forth.
            (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) source)))
              (goblins-workspace-last-goblin)
              (should (equal (funcall shown) "session-a"))
              (goblins-workspace-last-goblin)
              (should (equal (funcall shown) "session-c")))
            ;; Waiting goblins only.
            (goblins-workspace-next-waiting)
            (should (equal (funcall shown) "session-a"))
            (goblins-workspace-next-waiting)
            (should (equal (funcall shown) "session-c"))
            (goblins-workspace-previous-waiting)
            (should (equal (funcall shown) "session-a"))
            ;; Even in a folded group.
            (with-current-buffer sidebar
              (goblins--sidebar-toggle '(dir nil "/q"))
              (goblins--sidebar-render))
            (goblins-workspace-previous-waiting)
            (should (equal (funcall shown) "session-c"))
            (should (equal (with-current-buffer sidebar (get-text-property (point) 'goblins-id))
                           "session-c")))
        (kill-buffer dired)
        (kill-buffer notes)))))

(defmacro goblins-test--externals (specs &rest body)
  "Run BODY with external agents from SPECS, (VAR NAME DIRECTORY)..., each VAR
bound to a buffer in `goblins-external-agent-mode'."
  (declare (indent 1))
  `(let ,(mapcar (lambda (spec)
                   `(,(car spec) (with-current-buffer (generate-new-buffer ,(nth 1 spec))
                                   (setq default-directory ,(nth 2 spec))
                                   (goblins-external-agent-mode 1)
                                   (current-buffer))))
                 specs)
     (unwind-protect (progn ,@body)
       ,@(mapcar (lambda (spec)
                   `(when (buffer-live-p ,(car spec))
                      (let ((process (get-buffer-process ,(car spec))))
                        (when process (delete-process process)))
                      (kill-buffer ,(car spec))))
                 specs))))

(defvar goblins-test--sentinel-ran nil
  "Whether an external agent's own sentinel ran.")

(ert-deftest goblins-sidebar-lists-external-agents-with-the-goblins ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p")
                               (goblins-test--session "session-b" :cwd "/r"
                                                      :raid '(:id "r1" :name "zeta")))
    (goblins-test--externals ((here "*agent p*" "/p/") (there "*agent q*" "/q/"))
      (setq goblins-test--sentinel-ran nil)
      (with-current-buffer there
        (setq goblins-external-agent-name "aider")
        ;; Started after the mode, with a sentinel of its own.
        (let ((default-directory temporary-file-directory))
          (set-process-sentinel (start-process "goblins-test-external" there "sleep" "60")
                                (lambda (&rest _) (setq goblins-test--sentinel-ran t)))))
      (goblins--sidebar-render)
      ;; Under the directory of the goblins outside a raid, after them; a
      ;; directory of its own otherwise.  Never in a raid.
      (should (equal (goblins-test--sidebar-plain)
                     (concat "▾ ⚔ zeta · /r/\n  › session-b\n"
                             "\n▾ /p/ !1\n"
                             "  › session-a\n"
                             "    ! hello (package)\n"
                             "  » *agent p*\n"
                             "\n▾ /q/\n  » aider\n")))
      (should (eq (get-text-property (goblins--sidebar-find (cons 'external here))
                                     'goblins-external)
                  here))
      ;; Once its process exits, dimmed, without waiting for a redraw; its
      ;; own sentinel still runs.
      (let ((process (get-buffer-process there)))
        (kill-process process)
        (while (process-live-p process) (accept-process-output process 0.05))
        (accept-process-output nil 0.05)
        (should goblins-test--sentinel-ran))
      (goto-char (goblins--sidebar-find (cons 'external there)))
      (should (looking-at-p "  » aider · exited$"))
      (search-forward "aider")
      (should (eq (get-text-property (point) 'face) 'goblins-dim))
      ;; Movement stops on it; goblin keys refuse it.
      (goto-char (goblins--sidebar-find (cons 'external here)))
      (goblins-sidebar-next)
      (should (equal (get-text-property (point) 'goblins-group) '(dir nil "/q")))
      (goblins-sidebar-next)
      (should (eq (get-text-property (point) 'goblins-external) there))
      (should-error (goblins-sidebar-permissions) :type 'user-error)
      (should-error (goblins-sidebar-info) :type 'user-error)
      (should-error (goblins-sidebar-stop) :type 'user-error)
      ;; Turning the mode off, or killing the buffer, takes it away.
      (with-current-buffer here (goblins-external-agent-mode -1))
      (goblins--sidebar-render)
      (should-not (goblins--sidebar-find (cons 'external here)))
      (kill-buffer there)
      (goblins--sidebar-render)
      (should-not (string-match-p "»" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-lists-external-agents-without-a-server ()
  (goblins-test--sidebar nil
    (with-current-buffer source
      (setq goblins--snapshot nil goblins--notice "No server; r to reconnect"))
    (goblins--sidebar-render)
    (should (equal (goblins-test--sidebar-plain) "No server; g to reconnect\n"))
    (goblins-test--externals ((agent "*agent*" "/p/"))
      (should (equal (goblins-test--sidebar-plain)
                     "No server; g to reconnect\n\n▾ /p/\n  » *agent*\n")))
    ;; A server without goblins: only the agent.
    (with-current-buffer source
      (setq goblins--snapshot (list :instance "daemon-a" :sessions [] :permissions [])))
    (goblins-test--externals ((agent "*agent*" "/p/"))
      (should (equal (goblins-test--sidebar-plain) "▾ /p/\n  » *agent*\n")))
    (goblins--sidebar-render)
    (should (equal (goblins-test--sidebar-plain) "No running goblins\n"))))

(ert-deftest goblins-sidebar-external-agent-shows-its-own-icon ()
  (goblins-test--sidebar nil
    (goblins-test--externals ((agent "*agent*" "/p/"))
      (with-current-buffer agent
        (setq goblins-external-agent-icon '(:svg "claude.svg" :text "✻")))
      (goblins--sidebar-render)
      (should (string-match-p "  ✻ \\*agent\\*" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-workspace-selects-external-agents-like-goblins ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p"))
    (goblins-test--externals ((agent "*agent p*" "/p/"))
      (let ((notes (generate-new-buffer " *notes*"))
            (split-width-threshold 20)
            (goblins-request-popups nil))
        (unwind-protect
            (progn
              (terminal "session-a")
              (goblins--sidebar-render)
              (goblins-select-goblin source "session-a")
              ;; RET on its line: the agent window, with nothing beside it.
              (with-current-buffer sidebar
                (goto-char (goblins--sidebar-find (cons 'external agent)))
                (goblins-sidebar-dwim))
              (should (equal goblins--last-goblin (cons 'external agent)))
              (should (equal (goblins-test--layout) (list agent)))
              (should (eq (window-buffer) agent))
              (should (eq (selected-window) (goblins--agent-window)))
              ;; Shown, it has the bar; it never has the attached one.
              (let ((bar (lambda ()
                           (with-current-buffer sidebar
                             (let ((pos (goblins--sidebar-find (cons 'external agent))))
                               (cl-some (lambda (o) (and (overlay-get o 'display)
                                                         (get-text-property
                                                          0 'face (overlay-get o 'display))))
                                        (overlays-in pos (1+ pos))))))))
                (goblins--sidebar-update-active)
                (should (eq (funcall bar) 'goblins-sidebar-bar-shown))
                ;; Its own windows, kept while a goblin shows.
                (goblins--display-right notes)
                (goblins-select-goblin source "session-a")
                (should (equal (goblins-test--layout) (list (terminal "session-a"))))
                (goblins--sidebar-update-active)
                (should-not (funcall bar))
                (goblins-select-external agent)
                (should (equal (goblins-test--layout) (list agent notes))))
              (should (eq (window-buffer) agent))
              ;; Next and previous goblin, and the one selected before.
              (goblins-workspace-next-goblin)
              (should (equal goblins--last-goblin '("/tmp/goblins-test" . "session-a")))
              (goblins-workspace-next-goblin)
              (should (equal goblins--last-goblin (cons 'external agent)))
              (should (eq (with-current-buffer sidebar (get-text-property (point) 'goblins-external))
                          agent))
              (goblins-workspace-previous-goblin)
              (should (equal goblins--last-goblin '("/tmp/goblins-test" . "session-a")))
              (goblins-workspace-last-goblin)
              (should (equal goblins--last-goblin (cons 'external agent)))
              ;; The workspace's server is still the sidebar's, or the
              ;; default one.
              (should (eq (goblins--workspace-source) source))
              (should-not (goblins--selected-directory))
              ;; Re-entering the workspace brings it back.
              (goblins--remember-buffers)
              (delete-other-windows (goblins--agent-window))
              (goblins--workspace-restore source)
              (should (equal (goblins-test--layout) (list agent notes)))
              ;; Killed, it is forgotten; the agent window stays.
              (kill-buffer agent)
              (should-not goblins--last-goblin)
              (should-not (gethash (cons 'external agent) goblins--remembered-buffers))
              (should (equal (car (goblins-test--layout)) source)))
          (kill-buffer notes))))))

(ert-deftest goblins-request-popup-decides-from-other-windows ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p"))
    (let (decided)
      (terminal "session-a")
      (cl-letf (((symbol-function 'goblins--decide-record)
                 (lambda (record approved &optional _shown) (setq decided (list (plist-get record :id) approved)))))
        (goblins-select-goblin source "session-a")
        (should (eq (window-buffer) (terminal "session-a")))
        (goblins-request-popup-deny)
        (should (equal decided '("a" nil)))
        (goblins--popup-close)
        (should-error (goblins-request-popup-accept) :type 'user-error)))))

(ert-deftest goblins-workspace-quit-leaves-no-agent-window ()
  (goblins-test--workspace (list (goblins-test--session "session-a"))
    (terminal "session-a")
    (goblins-select-goblin source "session-a")
    (should (window-dedicated-p (goblins--agent-window)))
    (let ((goblins-workspace-quit-function #'ignore))
      (goblins-workspace-quit))
    (should-not (cl-some (lambda (w) (or (window-parameter w 'goblins-workspace)
                                         (window-parameter w 'goblins-key)
                                         (window-dedicated-p w)))
                         (goblins--main-windows)))))

(ert-deftest goblins-editor-files-open-right-of-their-goblin ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :agent_name "gribble"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (file (generate-new-buffer " *goblin file*"))
          (name (buffer-name source)))
      (unwind-protect
          (progn
            (with-current-buffer source (rename-buffer "*Goblins: /tmp/goblins-test*"))
            (with-current-buffer file (setq default-directory "/goblins:gribble:/tmp/"))
            (goblins-pin-host "gribble" "/tmp/goblins-test" "daemon-a" "session-a")
            (terminal "session-a")
            (goblins-tramp--server-switch-buffer
             (lambda (next &rest _) (funcall server-window next)) file)
            (should (equal (goblins-test--layout) (list (terminal "session-a") file))))
        (with-current-buffer source (rename-buffer name))
        (kill-buffer file)))))

;;;; The workspace's options

(defun goblins-test--named (name text)
  "Buffer NAME with TEXT, as a function of a user's configuration returns it."
  (with-current-buffer (get-buffer-create name)
    (erase-buffer)
    (insert text)
    (current-buffer)))

(defmacro goblins-test--configured (buffers rules &rest body)
  "Run BODY in a workspace of session-a and session-b, neither asking for
anything, with BUFFERS and RULES before the default entries of the options.
Buffers called \" *test ...\" are killed afterwards."
  (declare (indent 2))
  `(goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                  (goblins-test--session "session-b" :cwd "/p"))
     (let ((goblins-workspace-buffer-alist (append ,buffers goblins-workspace-buffer-alist))
           (goblins-workspace-display-buffer-alist
            (append ,rules goblins-workspace-display-buffer-alist))
           (split-width-threshold 20))
       (with-current-buffer source
         (setq goblins--snapshot (plist-put goblins--snapshot :permissions [])))
       (mapc #'terminal '("session-a" "session-b"))
       (unwind-protect (progn ,@body)
         (dolist (buffer (buffer-list))
           (when (string-prefix-p " *test " (buffer-name buffer)) (kill-buffer buffer)))))))

(defun goblins-test--window-side (buffer)
  "The side BUFFER's window is on, `main' for no side window, nil if hidden."
  (when-let* ((window (get-buffer-window buffer)))
    (or (window-parameter window 'window-side) 'main)))

(ert-deftest goblins-workspace-shows-configured-buffers-by-the-rules ()
  (let ((note (lambda (goblin)
                (when goblin
                  (goblins-test--named (format " *test note %s*" (goblins-goblin-id goblin))
                                       (plist-get (goblins-goblin-session goblin) :agent_name)))))
        (global (lambda (goblin)
                  (when (equal (goblins-goblin-id goblin) "session-a")
                    (goblins-test--named " *test global*" "")))))
    (goblins-test--configured `((note . ,note) (extra . ,global))
        '(((category . note) (display-buffer-in-side-window) (side . right) (window-width . 15))
          ;; A rule without a category covers what you open yourself too.
          (" \\*test docs" (display-buffer-in-side-window) (side . top)))
      ;; The global rules do not apply here.
      (let ((display-buffer-alist '((".*" display-buffer-same-window))))
        (goblins-select-goblin source "session-a")
        (let ((window (get-buffer-window " *test note session-a*")))
          (should (eq (window-parameter window 'window-side) 'right))
          (should (equal (with-current-buffer (window-buffer window) (buffer-string)) "session-a"))
          ;; The agent is selected, with an entry without a rule beside it.
          (should (eq (window-buffer) (terminal "session-a")))
          (should (equal (goblins-test--layout)
                         (list (terminal "session-a") (get-buffer " *test global*"))))
          (goblins--display-main (goblins-test--named " *test docs*" ""))
          (should (eq (goblins-test--window-side " *test docs*") 'top))
          ;; Another goblin: the same window shows its note; the entry that
          ;; returns nothing for it loses its window.
          (goblins-select-goblin source "session-b")
          (should (eq (get-buffer-window " *test note session-b*") window))
          (should (equal (goblins-test--layout) (list (terminal "session-b"))))
          ;; A window you close comes back with the next goblin.
          (delete-window window)
          (goblins-select-goblin source "session-a")
          (should (eq (goblins-test--window-side " *test note session-a*") 'right)))))))

(ert-deftest goblins-workspace-refresh-applies-changed-options ()
  (goblins-test--configured
      (list (cons 'note (lambda (_) (list (goblins-test--named " *test one*" "")
                                          (goblins-test--named " *test two*" "")))))
      nil
    (goblins-select-goblin source "session-a")
    (should (eq (goblins-test--window-side " *test one*") 'main))
    ;; Two buffers with one rule: each gets a slot of its own.
    (push '((category . note) (display-buffer-in-side-window) (side . bottom) (slot . 0))
          goblins-workspace-display-buffer-alist)
    (push '((category . sidebar) (display-buffer-in-side-window) (side . right))
          goblins-workspace-display-buffer-alist)
    (goblins-workspace-refresh)
    (should (equal (mapcar #'goblins-test--window-side (list " *test one*" " *test two*" sidebar))
                   '(bottom bottom right)))
    (should (equal (goblins-test--layout) (list (terminal "session-a"))))
    ;; The default entries can be left out; other ones keep working.
    (setq goblins-workspace-buffer-alist
          (cl-remove 'sidebar (cl-remove 'agent goblins-workspace-buffer-alist :key #'car)
                     :key #'car))
    (goblins-workspace-refresh)
    (goblins-select-goblin source "session-b")
    (should-not (get-buffer-window sidebar))
    (should-not (get-buffer-window (terminal "session-b")))
    (should (get-buffer-window " *test two*"))
    (should (goblins--in-workspace-p))
    ;; Without an agent, the other entries have the main windows.
    (pop goblins-workspace-display-buffer-alist)
    (pop goblins-workspace-display-buffer-alist)
    (dotimes (_ 2)
      (goblins-workspace-refresh)
      (should (equal (goblins-test--layout)
                     (list (get-buffer " *test one*") (get-buffer " *test two*")))))))

(ert-deftest goblins-workspace-agent-stays-in-a-main-window ()
  (goblins-test--configured
      (list (cons 'note (lambda (_) (goblins-test--named " *test note*" ""))))
      '(((category . agent) (display-buffer-in-side-window) (side . right))
        ((category . note) (display-buffer-in-direction) (direction . left)))
    (goblins-select-goblin source "session-a")
    (should (eq (goblins-test--window-side (terminal "session-a")) 'main))
    ;; Left of the agent, which is still the agent's window.
    (should (equal (goblins-test--layout)
                   (list (get-buffer " *test note*") (terminal "session-a"))))
    (goblins-select-goblin source "session-b")
    (should (eq (window-buffer) (terminal "session-b")))
    (should (equal (goblins-test--layout)
                   (list (get-buffer " *test note*") (terminal "session-b"))))
    ;; Also when the agent has its window first.
    (setq goblins-workspace-buffer-alist
          (append (cdr goblins-workspace-buffer-alist)
                  (list (car goblins-workspace-buffer-alist))))
    (goblins-workspace-refresh)
    (should (equal (goblins-test--layout)
                   (list (get-buffer " *test note*") (terminal "session-b"))))))

(ert-deftest goblins-workspace-restores-the-buffers-that-fit-once ()
  (goblins-test--configured
      (list (cons 'note (lambda (_) (get-buffer " *test shared*"))))
      nil
    (let ((files (mapcar (lambda (n) (goblins-test--named (format " *test file %d*" n) ""))
                         '(1 2 3))))
      (goblins-select-goblin source "session-a" (car files))
      (set-window-buffer (split-window nil nil 'below) (nth 1 files))
      (goblins-select-goblin source "session-b")
      ;; An entry returns a remembered buffer: it shows once, for that entry.
      (with-current-buffer (car files) (rename-buffer " *test shared*"))
      (goblins-select-goblin source "session-a")
      (should (equal (goblins-test--layout)
                     (list (terminal "session-a") (car files) (nth 1 files))))
      ;; Only what fits: here one window beside the agent.
      (goblins-select-goblin source "session-b")
      (let ((window-min-height 12))
        (goblins-select-goblin source "session-a")
        (should (equal (goblins-test--layout) (list (terminal "session-a") (car files))))))))

(ert-deftest goblins-workspace-keeps-the-dashboard-beside-a-new-agent ()
  "The dashboard holds the agent's place until its terminal attaches, and then
shows for its own entry."
  (goblins-test--configured nil nil
    (setq goblins-workspace-buffer-alist
          (append goblins-workspace-buffer-alist '((dashboard . goblins-dashboard-buffer))))
    (goblins--update-workspace nil)
    (should (equal (goblins-test--layout) (list source)))
    ;; A terminal is registered only after it shows.
    (let ((registered goblins--terminal-buffers)
          (goblins--terminal-buffers (make-hash-table :test #'equal)))
      (goblins--display-new-agent (terminal "session-a"))
      (should (equal (goblins-test--layout) (list (terminal "session-a") source)))
      (setq goblins--terminal-buffers registered))
    (goblins-workspace-refresh)
    (should (equal (goblins-test--layout) (list (terminal "session-a") source)))))

(ert-deftest goblins-workspace-restores-each-buffer-by-its-own-rule ()
  (goblins-test--configured nil
      '((" \\*test side" (display-buffer-in-side-window) (side . right)))
    (let ((side (goblins-test--named " *test side*" ""))
          (main (goblins-test--named " *test main*" "")))
      (puthash (cons "/tmp/goblins-test" "session-a") (list side) goblins--remembered-buffers)
      (puthash (cons "/tmp/goblins-test" "session-b") (list main) goblins--remembered-buffers)
      (goblins-select-goblin source "session-a")
      (should (eq (goblins-test--window-side side) 'right))
      (goblins-select-goblin source "session-b")
      (should (eq (goblins-test--window-side main) 'main))
      (goblins-select-goblin source "session-a")
      (should (eq (goblins-test--window-side side) 'right)))))

(ert-deftest goblins-workspace-rules-cover-status-and-the-reader ()
  "The dashboard follows the rules, and a message opens beside the agent when
its list is in a side window, which cannot be split."
  (goblins-test--configured nil
      '(("\\*Goblins: " (display-buffer-in-side-window) (side . top))
        (" \\*test messages" (display-buffer-in-side-window) (side . bottom)))
    (goblins-select-goblin source "session-a")
    (let ((goblins--connection t))
      (cl-letf (((symbol-function 'goblins-refresh) #'ignore))
        (goblins-status "/tmp/goblins-test")))
    (should (eq (goblins-test--window-side source) 'top))
    (unwind-protect
        (progn
          (goblins--display-main
           (goblins-messages-buffer (goblins-selected-goblin) " *test messages*"))
          (goblins-messages-read)
          (should (equal (buffer-name (window-buffer)) goblins--message-buffer-name))
          (should (eq (goblins-test--window-side (window-buffer)) 'main))
          (should (get-buffer-window " *test messages*")))
      (kill-buffer goblins--message-buffer-name))))

(ert-deftest goblins-workspace-keeps-editor-approvals-without-a-request-entry ()
  (goblins-test--configured nil nil
    (setq goblins-workspace-buffer-alist
          (cl-remove 'request goblins-workspace-buffer-alist :key #'car))
    (with-current-buffer source
      (setq goblins--snapshot
            (plist-put goblins--snapshot :permissions
                       (vector (goblins-test--request-in "r" "session-b" "pending")))))
    (let ((goblins--pending-edits
           (list (list :goblin "gribble" :files '("/tmp/msg") :live #'always))))
      (goblins-select-goblin source "session-a")
      (goblins-select-goblin source "session-b")
      (should (string-match-p "gribble wants to open"
                              (with-current-buffer
                                  (window-buffer (get-buffer-window goblins--popup-buffer-name))
                                (buffer-string))))
      ;; Settled: the permission request stays out of the way.
      (setq goblins--pending-edits nil)
      (goblins--popup-edits-changed)
      (should-not (get-buffer-window goblins--popup-buffer-name)))))

(ert-deftest goblins-workspace-survives-a-failing-entry ()
  (goblins-test--configured
      (list (cons 'broken (lambda (_) (error "No notes")))
            (cons 'note (lambda (_) (goblins-test--named " *test note*" ""))))
      nil
    (let (said)
      (cl-letf (((symbol-function 'message) (lambda (&rest args) (push (apply #'format args) said))))
        (goblins-select-goblin source "session-a"))
      (should (cl-some (lambda (text) (string-match-p "broken.*No notes" text)) said))
      (should (equal (goblins-test--layout)
                     (list (terminal "session-a") (get-buffer " *test note*")))))))

(ert-deftest goblins-workspace-shows-a-later-request-by-its-rule ()
  (goblins-test--configured nil
      '(((category . request) (display-buffer-in-side-window) (side . top)))
    (goblins-select-goblin source "session-a")
    (should-not (get-buffer-window goblins--popup-buffer-name))
    (with-current-buffer source
      (setq goblins--snapshot
            (plist-put goblins--snapshot :permissions
                       (vector (goblins-test--request-in "r" "session-a" "pending"))))
      (run-hook-with-args 'goblins-request-hook (aref (plist-get goblins--snapshot :permissions) 0)))
    (should (eq (goblins-test--window-side goblins--popup-buffer-name) 'top))
    (should (eq (window-buffer) (terminal "session-a")))))

(ert-deftest goblins-workspace-keeps-a-hidden-sidebar-hidden ()
  (goblins-test--configured nil nil
    (goblins-select-goblin source "session-a")
    (goblins-sidebar-toggle)
    (goblins-select-goblin source "session-b")
    (goblins-workspace-refresh)
    (should-not (get-buffer-window sidebar))
    (goblins-sidebar-toggle)
    (should (get-buffer-window sidebar))))

(ert-deftest goblins-workspace-inboxes-update-side-by-side ()
  "Two inboxes, of all goblins and of the selected one, both follow the
conversations, and opening one leaves them in view."
  (goblins-test--configured
      (list (cons 'inbox (lambda (_) (goblins-inbox-buffer)))
            (cons 'mine (lambda (goblin) (goblins-inbox-buffer goblin " *test mine*"))))
      '(((category . inbox) (display-buffer-in-side-window) (side . bottom))
        ((category . mine) (display-buffer-in-side-window) (side . top)))
    (unwind-protect
        (let ((text (lambda (name) (with-current-buffer name (buffer-string))))
              (ask (lambda (id subject)
                     (list :id (concat "c-" id) :sender id :name id :subject subject :status "open"
                           :created 1000 :unread 1
                           :messages (list (list :id (concat "m-" id) :sender id :body subject))))))
          (goblins-select-goblin source "session-b")
          (goblins-select-goblin source "session-a")
          (with-current-buffer source
            (setq goblins--questions-instance goblins--instance
                  goblins--questions (list (funcall ask "session-a" "Mine")
                                           (funcall ask "session-b" "Theirs")))
            (goblins--questions-changed))
          (should (string-match-p "Mine" (funcall text goblins--questions-list)))
          (should (string-match-p "Theirs" (funcall text goblins--questions-list)))
          (should (string-match-p "Mine" (funcall text " *test mine*")))
          (should-not (string-match-p "Theirs" (funcall text " *test mine*")))
          (select-window (get-buffer-window goblins--questions-list))
          (goto-char (point-min))
          (call-interactively (key-binding (kbd "RET")))
          (should (eq (window-buffer) (get-buffer goblins--question-reader)))
          (should (get-buffer-window goblins--questions-list))
          (should (get-buffer-window " *test mine*")))
      (dolist (name (list goblins--questions-list goblins--question-reader))
        (when (get-buffer name) (kill-buffer name))))))

(ert-deftest goblins-view-functions-return-named-buffers ()
  "The building blocks return buffers without showing them, several of a
view at once, and nothing for an external agent."
  (goblins-test--configured nil nil
    (goblins-test--externals ((agent " *test agent*" "/p/"))
      (goblins-select-goblin source "session-a")
      (let* ((windows (window-list))
             (goblin (goblins-selected-goblin))
             (views (list (goblins-info-buffer goblin " *test info*")
                          (goblins-info-buffer '("/tmp/goblins-test" . "session-b") " *test info b*")
                          (goblins-permissions-buffer goblin " *test permissions*")
                          (goblins-messages-buffer goblin " *test messages*")
                          (goblins-messages-buffer nil " *test all messages*"))))
        (should (equal (mapcar #'buffer-name views)
                       '(" *test info*" " *test info b*" " *test permissions*" " *test messages*"
                         " *test all messages*")))
        (should (eq (goblins-dashboard-buffer goblin) source))
        (should-not (goblins-raid-buffer goblin))
        (should (equal (window-list) windows))
        ;; Each follows the snapshot.
        (with-current-buffer source
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vector (goblins-test--session "session-a" :agent_name "first")
                                   (goblins-test--session "session-b" :agent_name "second"))))
          (goblins--views-after-snapshot))
        (should (string-match-p "first" (with-current-buffer " *test info*" (buffer-string))))
        (should (string-match-p "second" (with-current-buffer " *test info b*" (buffer-string))))
        (goblins-select-external agent)
        (should (eq (goblins-goblin-id (goblins-selected-goblin)) agent))
        (dolist (function '(goblins-goblin-session goblins-goblin-snapshot goblins-info-buffer
                                                   goblins-permissions-buffer goblins-raid-buffer
                                                   goblins-inbox-buffer goblins-messages-buffer))
          (should-not (funcall function (goblins-selected-goblin))))))))

;;; Views

(defun goblins-test--request-in (id session state &optional package)
  (list :id id :session session :approval (concat "approval-" id) :agent_name session
        :package (or package "hello") :reason "because" :state state :kind "package"))

(defmacro goblins-test--view (snapshot-permissions &rest body)
  "Run BODY in a status buffer holding two goblins and SNAPSHOT-PERMISSIONS."
  (declare (indent 1))
  `(let ((source (generate-new-buffer " *goblins test source*")))
     (unwind-protect
         (progn
           (with-current-buffer source
             (goblins-status-mode)
             (setq goblins--directory "/tmp/goblins-test" goblins--instance "daemon-a"
                   goblins--decisions (make-hash-table :test #'equal)
                   goblins--snapshot
                   (list :instance "daemon-a"
                         :sessions (vector (goblins-test--session
                                            "session-a" :cwd "/p/one" :packages ["fish"]
                                            :raid '(:id "r1" :name "crew" :owner "session-b"))
                                           (goblins-test--session "session-b" :cwd "/p/one"))
                         :raids [(:id "r1" :name "crew"
                                  :members [(:id "session-a" :agent_name "session-a") (:id "session-b" :agent_name "session-b")])]
                         :permissions (vconcat ,snapshot-permissions))))
           ,@body)
       (dolist (name (list goblins--info-buffer-name goblins--permissions-buffer-name))
         (when (get-buffer name) (kill-buffer name)))
       (kill-buffer source))))

(ert-deftest goblins-permissions-view-focuses-the-current-request-and-folds-history ()
  (goblins-test--view (list (goblins-test--request-in "r1" "session-a" "ready" "fish")
                            (goblins-test--request-in "r2" "session-b" "pending" "other")
                            (goblins-test--request-in "r3" "session-a" "denied" "curl")
                            (goblins-test--request-in "r4" "session-a" "pending" "ripgrep"))
    (with-current-buffer (goblins--permissions-buffer source "session-a")
      (let ((text (buffer-string)))
        ;; Scoped to the selected goblin.
        (should-not (string-match-p "other" text))
        (should (string-match-p "Current request" text))
        (should (< (string-match "ripgrep" text) (string-match "History (2)" text)))
        ;; Newest history first.
        (should (< (string-match "curl" text) (string-match "fish" text))))
      (should (equal (oref (magit-current-section) value) "r4"))
      (should (string-match-p "ripgrep" (buffer-substring (line-beginning-position)
                                                          (line-end-position))))
      (dolist (id '("r1" "r3"))
        (should (oref (goblins--find-request-section id) hidden)))
      (should-not (oref (goblins--find-request-section "r4") hidden)))))

(ert-deftest goblins-permissions-view-focuses-newly-arrived-requests ()
  (goblins-test--view (list (goblins-test--request-in "r1" "session-a" "ready"))
    (with-current-buffer (goblins--permissions-buffer source "session-a")
      (should (equal (plist-get (goblins--view-session-record) :id) "session-a"))
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put (copy-sequence goblins--snapshot) :permissions
                         (vector (goblins-test--request-in "r1" "session-a" "ready")
                                 (goblins-test--request-in "r2" "session-a" "pending")))))
      (goblins--permissions-render)
      (should (equal (oref (magit-current-section) value) "r2")))))

(ert-deftest goblins-permissions-view-decides-through-the-status-buffer ()
  (goblins-test--view (list (goblins-test--request-in "r1" "session-a" "pending"))
    (let (decided)
      (cl-letf (((symbol-function 'goblins--decide-record)
                 (lambda (record approved &optional _shown)
                   (setq decided (list (current-buffer) (plist-get record :id) approved)))))
        (with-current-buffer (goblins--permissions-buffer source "session-a")
          (goblins-permissions-accept)
          (should (equal decided (list source "r1" t)))
          (goblins-permissions-deny)
          (should (equal decided (list source "r1" nil))))))))

(ert-deftest goblins-info-view-shows-what-the-daemon-knows ()
  (goblins-test--view (list (goblins-test--request-in "r1" "session-a" "ready" "fish")
                            (goblins-test--request-in "r2" "session-a" "denied" "curl"))
    (with-current-buffer (goblins--info-buffer source "session-a")
      (let ((text (buffer-string)))
        (should (string-match-p "Directory +/p/one" text))
        (should (string-match-p "Granted +fish" text))
        (should (string-match-p "fish +ready" text))
        (should (string-match-p "curl +denied" text))
        (should (string-match-p "Name +crew" text))
        (should (string-match-p "Owner +session-b" text))
        (should (string-match-p "Members +session-a, session-b" text)))
      ;; A resumed goblin says from what, and what it had to skip.
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vconcat (mapcar (lambda (s)
                                            (if (equal (plist-get s :id) "session-a")
                                                (append (list :recreated_from "k3f9x2ab"
                                                              :skipped [(:name "cowsay" :reason "gone")])
                                                        s)
                                              s))
                                          (plist-get goblins--snapshot :sessions))))))
      (goblins--info-render)
      (should (string-match-p "Resumed from +k3f9x2ab" (buffer-string)))
      (should (string-match-p "Skipped +cowsay (gone)" (buffer-string)))
      ;; Extra sections plug in.
      (let ((goblins-info-section-functions
             (cons (lambda (session _snapshot)
                     (insert "EXTRA " (plist-get session :id)))
                   goblins-info-section-functions)))
        (goblins--info-render)
        (should (string-match-p "EXTRA session-a" (buffer-string)))))))

(ert-deftest goblins-sidebar-runs-in-the-project-at-point ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one")
                               (goblins-test--session "session-b"))
    (let (call)
      (cl-letf (((symbol-function 'goblins-run)
                 (lambda (&optional directory display _ask) (setq call (list directory display))))
                ((symbol-function 'project-prompt-project-dir) (lambda () "/chosen/")))
        (goto-char (point-min))
        ;; The directory group heading, then the goblin under it.
        (goblins-sidebar-run)
        (should (equal call '("/p/one" nil)))
        (goblins-sidebar-next)
        (setq call nil)
        (goblins-sidebar-run)
        (should (equal (car call) "/p/one"))
        (goblins-sidebar-run-in-project)
        (should (equal call '("/chosen/" nil)))
        ;; A goblin without a directory, and a raid-less unknown group, cannot run.
        (goto-char (point-min))
        (goblins-sidebar-next 3)
        (should-error (goblins-sidebar-run) :type 'user-error)))))

(defmacro goblins-test--projects (vars &rest body)
  "Run BODY with VARS, (ROOT INSIDE PLAIN), bound to real directories: a
project's root, a directory inside it and a directory in no project."
  (declare (indent 1))
  `(let* ((base (file-name-as-directory (make-temp-file "goblins-projects" t)))
          (,(nth 0 vars) (expand-file-name "goblins" base))
          (,(nth 1 vars) (expand-file-name "goblins/emacs" base))
          (,(nth 2 vars) (expand-file-name "plain" base))
          (project-find-functions
           (list (lambda (dir)
                   (let ((root (file-name-as-directory ,(nth 0 vars))))
                     (and (string-prefix-p root (file-name-as-directory (expand-file-name dir)))
                          (cons 'transient root))))))
          (goblins-sidebar-width 80))
     (make-directory ,(nth 1 vars) t)
     (make-directory ,(nth 2 vars) t)
     (clrhash goblins--sidebar-projects)
     (unwind-protect (progn ,@body)
       (clrhash goblins--sidebar-projects)
       (delete-directory base t))))

(ert-deftest goblins-sidebar-names-projects-on-directory-headings ()
  (goblins-test--projects (root inside plain)
    (goblins-test--sidebar
        (list (goblins-test--session "session-a" :cwd root)
              (goblins-test--session "session-b" :cwd inside)
              (goblins-test--session "session-c" :cwd plain))
      (let ((text (goblins-test--sidebar-plain)))
        ;; A project's root and a directory inside it show the project's
        ;; name and their own path; another directory keeps its path.
        (should (string-match-p (concat "^▾ goblins (" (regexp-quote (abbreviate-file-name root))
                                        ") !1$")
                                text))
        (should (string-match-p (concat "^▾ goblins (" (regexp-quote (abbreviate-file-name inside))
                                        ")$")
                                text))
        (should (string-match-p (concat "^▾ " (regexp-quote (abbreviate-file-name plain)) "/$")
                                text)))
      (goto-char (point-min))
      (search-forward "▾ goblins")
      (should (eq (get-text-property (1- (point)) 'face) 'goblins-sidebar-project))
      (should (equal (get-text-property (point) 'help-echo) root))
      (search-forward (abbreviate-file-name plain))
      (should (eq (get-text-property (1- (point)) 'face) 'goblins-sidebar-directory))
      ;; The path is cut to the room left; without room, only the name shows.
      (should (equal (substring-no-properties (goblins--sidebar-directory-label root 18))
                     (concat "goblins (" (truncate-string-to-width
                                          (abbreviate-file-name root) 8 nil nil "…")
                             ")")))
      (should (equal (substring-no-properties (goblins--sidebar-directory-label root))
                     "goblins")))))

(ert-deftest goblins-sidebar-merges-a-raid-in-one-project ()
  (goblins-test--projects (root inside _plain)
    (goblins-test--sidebar
        (list (goblins-test--session "session-a" :cwd root :raid '(:id "r1" :name "crew"))
              (goblins-test--session "session-b" :cwd root :raid '(:id "r1" :name "crew"))
              (goblins-test--session "session-c" :cwd root :raid '(:id "r2" :name "split"))
              (goblins-test--session "session-d" :cwd inside :raid '(:id "r2" :name "split")))
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :raids [(:id "r1" :name "crew" :paused t)])))
      (goblins--sidebar-render)
      (should (equal (goblins-test--sidebar-plain)
                     (concat "▾ ⚔ crew · paused · goblins !1\n  › session-a\n"
                             "    ! hello (package)\n  › session-b\n"
                             "\n▾ ⚔ split\n  ▾ goblins (" (abbreviate-file-name root) ")\n"
                             "    › session-c\n"
                             "\n  ▾ goblins (" (abbreviate-file-name inside) ")\n"
                             "    › session-d\n")))
      ;; The merged heading is the raid's: RET opens its page, TAB folds the
      ;; raid, and c runs a goblin in its directory.
      (goto-char (point-min))
      (should (equal (get-text-property (point) 'goblins-raid) "crew"))
      (should (equal (goblins--sidebar-directory-at-point) root))
      (goblins-sidebar-fold)
      (should (string-match-p "\\`▸ ⚔ crew · paused · goblins !1\n▾ ⚔ split"
                              (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-keeps-a-merged-raids-directory-fold ()
  (let ((sessions (list (goblins-test--session "session-a" :cwd "/p" :raid '(:id "r1" :name "crew"))
                        (goblins-test--session "session-b" :cwd "/q" :raid '(:id "r1" :name "crew")))))
    (goblins-test--sidebar sessions
      ;; Split: fold /p.
      (goto-char (goblins--sidebar-find '(group dir "r1" "/p")))
      (goblins-sidebar-fold)
      (should (member '(dir "r1" "/p") goblins--sidebar-toggled))
      ;; Merged once session-b leaves /q: n reaches session-a without
      ;; touching the hidden fold of /p.
      (with-current-buffer source
        (setq goblins--snapshot (plist-put goblins--snapshot :sessions (vector (car sessions)))))
      (goblins--sidebar-render)
      (goto-char (point-max))
      (goblins-sidebar-next-pending)
      (should (equal (get-text-property (point) 'goblins-id) "session-a"))
      (should (member '(dir "r1" "/p") goblins--sidebar-toggled))
      ;; Split again: /p is still folded.
      (with-current-buffer source
        (setq goblins--snapshot (plist-put goblins--snapshot :sessions (vconcat sessions))))
      (goblins--sidebar-render)
      (should (string-match-p "▸ /p/" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-looks-up-projects-safely ()
  (let ((goblins--sidebar-projects (make-hash-table :test #'equal))
        (asked nil))
    (let ((project-find-functions (list (lambda (dir) (push dir asked) (error "Broken")))))
      ;; A failing backend means no project, once per directory.
      (should-not (goblins--sidebar-project temporary-file-directory))
      (should-not (goblins--sidebar-project temporary-file-directory))
      (should (= (length asked) 1))
      ;; Remote, missing and unknown directories are not looked up.
      (should-not (goblins--sidebar-project "/ssh:host:/srv"))
      (should-not (goblins--sidebar-project "/nonexistent/goblins"))
      (should-not (goblins--sidebar-project ""))
      (should (= (length asked) 1)))))

(ert-deftest goblins-sidebar-recovers-when-its-status-buffer-is-killed ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p"))
    (let ((refreshed nil))
      (kill-buffer source)
      (goblins--sidebar-render)
      (should (string-match-p "No server" (buffer-string)))
      (cl-letf (((symbol-function 'goblins-refresh) (lambda () (setq refreshed t))))
        (goblins-sidebar-refresh))
      (should refreshed)
      (should (buffer-live-p goblins--sidebar-source))
      (kill-buffer goblins--sidebar-source))))

;;; Raids

(defmacro goblins-test--raid-sidebar (&rest body)
  "Run BODY in a sidebar over two raid members, a loner and a stopped goblin."
  (declare (indent 0))
  `(goblins-test--sidebar
       (list (goblins-test--session "session-a" :cwd "/p/one"
                                    :raid '(:id "r1" :name "crew" :owner "session-a"))
             (goblins-test--session "session-b" :cwd "/p/one"
                                    :raid '(:id "r1" :name "crew" :owner "session-a"))
             (goblins-test--session "session-c" :cwd "/p/two")
             (goblins-test--session "session-d" :cwd "/p/two" :state "stopped"))
     (with-current-buffer source
       (setq goblins--connection t goblins--subscription "s"
             goblins--snapshot
             (plist-put goblins--snapshot :raids
                        [(:id "r1" :name "crew" :owner "session-a"
                          :members [(:id "session-a" :agent_name "session-a" :name "shell"
                                     :state "running" :owner t)
                                    (:id "session-b" :agent_name "session-b" :name "shell"
                                     :state "running" :owner :json-false :role "reviewer")])])))
     (goblins--sidebar-render)
     ,@body))

(defmacro goblins-test--raid-calls (var &rest body)
  "Run BODY with `goblins--host-call' recording (METHOD . PARAMS) in VAR."
  (declare (indent 1))
  `(let (,var)
     (cl-letf (((symbol-function 'goblins--host-call)
                (lambda (_source method params) (push (cons method params) ,var) nil))
               ((symbol-function 'goblins--display-main) #'ignore))
       ,@body)))

(ert-deftest goblins-sidebar-grants-capture-the-line-before-reading-a-path ()
  (goblins-test--raid-sidebar
    (with-current-buffer source (setq goblins--features '("path-grants")))
    (goblins-test--raid-calls calls
      (goto-char (point-min))
      (cl-letf (((symbol-function 'read-file-name)
                 (lambda (_prompt _dir _default mustmatch &rest _)
                   (should mustmatch)
                   (with-current-buffer sidebar (re-search-forward "session-a"))
                   "/tmp/checkout/")))
        (call-interactively (key-binding (kbd "+ f"))))
      (should (equal (pop calls)
                     '(sessions.grant :raid "r1" :path "/tmp/checkout" :readonly :json-false)))
      (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) "/tmp/a file")))
        (call-interactively (key-binding (kbd "+ F"))))
      (should (equal (pop calls)
                     '(sessions.grant :session "session-a" :path "/tmp/a file" :readonly t)))
      (cl-letf (((symbol-function 'read-file-name)
                 (lambda (&rest _) (setq goblins--instance "daemon-b") "/tmp/other")))
        (should-error (goblins-sidebar-grant-read-write) :type 'user-error))
      (goto-char (point-min))
      (re-search-forward "/p/two")
      (should-error (goblins-sidebar-grant-read-only) :type 'user-error)
      (should-not calls))))

(ert-deftest goblins-grant-path-returns-the-remote-daemons-local-path ()
  (cl-letf (((symbol-function 'goblins--host-file)
             (lambda (_daemon _path) "/ssh:box:/home/u/"))
            ((symbol-function 'read-file-name)
             (lambda (&rest _) "/ssh:box:/home/u/x")))
    (should (equal (goblins--read-grant-path "/ssh:box:/run/goblins" "Grant: ")
                   "/home/u/x"))))

(ert-deftest goblins-grant-path-refuses-a-file-on-another-machine ()
  (cl-letf (((symbol-function 'read-file-name)
             (lambda (&rest _) "/ssh:other:/tmp/file")))
    (should-error (goblins--read-grant-path "/tmp/goblins-test" "Grant: ")
                  :type 'user-error)))

(ert-deftest goblins-sidebar-revoke-completes-only-explicit-destinations ()
  (goblins-test--raid-sidebar
    (with-current-buffer source
      (setq goblins--features '("path-grants"))
      (let ((sessions (plist-get goblins--snapshot :sessions)))
        (setf (plist-get (aref sessions 0) :grants)
              [(:kind "configuration" :path "/protected")
               (:kind "explicit" :path "/gone" :source_path "/resolved")]
              (plist-get (aref sessions 1) :grants)
              [(:kind "explicit" :path "/gone") (:kind "explicit" :path "/second")]
              (plist-get (aref sessions 2) :grants)
              [(:kind "explicit" :path "/unrelated")])))
    (goblins-test--raid-calls calls
      (goto-char (point-min))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices _predicate match &rest _)
                   (should match)
                   (should (equal (sort choices #'string<) '("/gone" "/second")))
                   "/second")))
        (call-interactively (key-binding (kbd "+ r"))))
      (should (equal (pop calls) '(sessions.revoke :raid "r1" :path "/second")))
      (re-search-forward "session-a")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (should (equal choices '("/gone"))) "/gone")))
        (goblins-sidebar-revoke-path))
      (should (equal (pop calls) '(sessions.revoke :session "session-a" :path "/gone"))))))

(ert-deftest goblins-sidebar-grant-reports-partial-raid-errors ()
  (goblins-test--raid-sidebar
    (with-current-buffer source (setq goblins--features '("path-grants")))
    (goto-char (point-min))
    (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) "/tmp/file"))
              ((symbol-function 'goblins--host-call)
               (lambda (&rest _)
                 '(:propagation [(:session "session-a" :error nil)
                                 (:session "session-b" :error "mode conflict")]))))
      (should (string-match-p
               "1 of 2 failed.*session-b: mode conflict"
               (error-message-string
                (should-error (goblins-sidebar-grant-read-only) :type 'user-error)))))))

(ert-deftest goblins-info-shows-grant-modes-kinds-and-destinations ()
  (with-temp-buffer
    (goblins--info-grants
     '(:grants [(:path "/config" :readonly t :kind "configuration")
                (:path "/alias" :source_path "/source" :readonly :json-false :kind "explicit")])
     nil)
    (should (string-match-p "read-only +configuration +/config" (buffer-string)))
    (should (string-match-p "read-write +explicit +/alias" (buffer-string)))
    (should-not (string-match-p "/source" (buffer-string)))))

(defmacro goblins-test--manifest (var json &rest body)
  "Run BODY with VAR naming a temporary manifest file holding JSON."
  (declare (indent 2))
  `(let ((,var (make-temp-file "goblins-config" nil ".json" ,json))
         (goblins--integrations (make-hash-table :test #'equal)))
     (unwind-protect (progn ,@body) (delete-file ,var))))

(ert-deftest goblins-integration-comes-from-the-configuration-file ()
  (goblins-test--manifest file
      "{\"api\":2,\"goblins\":{\"goblins-claude\":{\"integration\":\"claude\"},\"codex\":{\"integration\":\"codex\"},\"shell\":{\"integration\":null},\"plain\":{}}}"
    (let ((of (lambda (name) (goblins--session-integration
                              (list :configuration file :name name)))))
      (should (equal (funcall of "goblins-claude") "claude"))
      (should (equal (funcall of "codex") "codex"))
      (should-not (funcall of "shell"))
      (should-not (funcall of "plain"))
      (should-not (funcall of "missing"))
      ;; Read once: the configuration never changes.
      (with-temp-file file (insert "{}"))
      (should (equal (funcall of "goblins-claude") "claude"))))
  (goblins-test--manifest file "{not json"
    (should-not (goblins--session-integration (list :configuration file :name "x"))))
  (should-not (goblins--session-integration
               (list :configuration "/nonexistent/goblins-config.json" :name "x")))
  (should-not (goblins--session-integration (list :configuration nil :name "x"))))

(ert-deftest goblins-agent-icons-follow-the-integration ()
  (goblins-test--manifest file
      "{\"goblins\":{\"c\":{\"integration\":\"claude\"},\"x\":{\"integration\":\"codex\"},\"a\":{\"integration\":\"aider\"},\"s\":{}}}"
    (let ((icon (lambda (name)
                  (substring-no-properties
                   (goblins--agent-icon (list :configuration file :name name))))))
      ;; Without images, each icon is its text.
      (should (equal (funcall icon "c") "✻"))
      (should (equal (funcall icon "x") "◎"))
      (should (equal (funcall icon "a") "›"))
      (should (equal (funcall icon "s") "›"))
      ;; Users add their own.
      (let ((goblins-agent-icons (cons '("aider" :text "A" :color "red") goblins-agent-icons)))
        (should (equal (funcall icon "a") "A"))
        (should (equal (get-text-property 0 'face (goblins--agent-icon
                                                   (list :configuration file :name "a")))
                       '(:foreground "red")))))))

(ert-deftest goblins-icons-fall-back-to-text-unless-the-svg-can-be-made ()
  (let ((goblins--icon-images (make-hash-table :test #'equal))
        (spec '(:svg "terminal.svg" :color "red" :text "›"))
        made)
    (should (file-readable-p (expand-file-name "terminal.svg" goblins--icons-directory)))
    (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
              ((symbol-function 'image-type-available-p) (lambda (_) t))
              ((symbol-function 'create-image)
               (lambda (file &rest props) (setq made (cons file props)) (list 'image :file file))))
      (let ((icon (goblins--icon spec)))
        (should (equal (get-text-property 0 'display icon)
                       (list 'image :file (expand-file-name "terminal.svg"
                                                            goblins--icons-directory))))
        ;; Sized to the line, at most two columns wide, unscaled, in its colour.
        (should (eq (cadr made) 'svg))
        (should (equal (plist-get (cdddr made) :height) (round (* 0.8 (frame-char-height)))))
        (should (equal (plist-get (cdddr made) :max-width) (* 2 (frame-char-width))))
        (should (equal (plist-get (cdddr made) :scale) 1))
        (should (equal (plist-get (cdddr made) :foreground) "red")))
      ;; Made once per file, colour and size.
      (setq made nil)
      (goblins--icon spec)
      (should-not made)
      ;; A missing file shows the text.
      (should (equal (substring-no-properties (goblins--icon '(:svg "missing.svg" :text "?")))
                     "?")))
    (dolist (failure (list (lambda (&rest _) nil) (lambda (&rest _) (error "Bad SVG"))))
      (clrhash goblins--icon-images)
      (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
                ((symbol-function 'image-type-available-p) (lambda (_) t))
                ((symbol-function 'create-image) failure))
        (should (equal (substring-no-properties (goblins--icon spec)) "›"))))
    ;; A face gives its foreground.
    (make-face 'goblins-test-red)
    (set-face-foreground 'goblins-test-red "red")
    (should (equal (goblins--icon-color 'goblins-test-red) "red"))
    (should (equal (goblins--icon-color "blue") "blue"))))

(ert-deftest goblins-sidebar-ret-on-a-raid-opens-its-page ()
  (goblins-test--raid-sidebar
    (let (shown)
      (cl-letf (((symbol-function 'goblins--display-main) (lambda (b) (setq shown b))))
        (goto-char (point-min))
        (should (equal (get-text-property (point) 'goblins-raid) "crew"))
        (goblins-sidebar-dwim)
        (should (eq (buffer-local-value 'goblins--view-source shown) source))
        (should (equal (buffer-local-value 'goblins--view-session shown) "crew"))
        ;; Directory headings still fold.
        (re-search-forward "^▾ /p/two/")
        (beginning-of-line)
        (goblins-sidebar-dwim)
        (should-not (string-match-p "session-c" (buffer-string)))
        (kill-buffer shown)))))

(ert-deftest goblins-raid-page-lists-members-and-who-could-join ()
  (goblins-test--raid-sidebar
    (let ((page (goblins--raid-buffer source "crew")))
      (unwind-protect
          (with-current-buffer page
            (let ((text (substring-no-properties (buffer-string))))
              (should (string-match-p "raid crew +2 members · owner session-a" text))
              (should (string-match-p "Members (2)" text))
              (should (string-match-p "session-a (shell)  owner" text))
              (should (string-match-p "session-b (shell)  reviewer" text))
              (should (string-match-p "Available to invite (1)\n.*session-c" text))
              ;; Stopped goblins and members are not candidates.
              (should-not (string-match-p "Available[^z]*session-d" text)))
            (goblins-raid-next)
            (should (equal (get-text-property (point) 'goblins-id) "session-a"))
            (goblins-raid-next)
            (goblins-raid-next)
            (should (eq (get-text-property (point) 'goblins-raid-line) 'candidate))
            (goblins-raid-previous 2)
            (should (equal (get-text-property (point) 'goblins-id) "session-a"))
            ;; Snapshot changes redraw it; a dissolved raid says so.
            (with-current-buffer source
              (setq goblins--snapshot (plist-put goblins--snapshot :raids [])))
            (with-current-buffer source (goblins--views-after-snapshot))
            (should (string-match-p "no longer exists" (buffer-string))))
        (kill-buffer page)))))

(ert-deftest goblins-raid-page-invites-and-kicks ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (let ((page (goblins--raid-buffer source "crew")))
        (unwind-protect
            (with-current-buffer page
              ;; On a candidate line, i invites that goblin.
              (goto-char (point-min))
              (re-search-forward "session-c")
              (goblins-raid-invite)
              (should (equal (pop calls)
                             '(raids.invite :raid "crew" :sessions ["session-c"])))
              ;; Elsewhere it asks which goblin.
              (goto-char (point-min))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt choices &rest _) (car (goblins-test--choices choices)))))
                (goblins-raid-invite))
              (should (equal (car (pop calls)) 'raids.invite))
              ;; x kicks the member at point after confirming; candidates cannot be kicked.
              (goto-char (point-min))
              (re-search-forward "session-b (shell)")
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt)
                                                       (should-not (string-match-p "owner" prompt))
                                                       t)))
                (goblins-raid-kick))
              (should (equal (pop calls) '(raids.kick :raid "crew" :session "session-b")))
              (goto-char (point-min))
              (re-search-forward "session-a (shell)")
              (let (asked)
                (cl-letf (((symbol-function 'y-or-n-p)
                           (lambda (prompt) (setq asked prompt) nil)))
                  (goblins-raid-kick))
                (should (string-match-p "pauses the raid" asked))
                (should-not calls))
              (goto-char (point-min))
              (re-search-forward "session-c")
              (should-error (goblins-raid-kick) :type 'user-error))
          (kill-buffer page))))))

(ert-deftest goblins-raid-page-and-status-warn-when-the-log-fails ()
  (should-not (goblins--messaging-warning '(:messaging (:audit_failed :false
                                                        :raid_audit_failed :false))))
  (should-not (goblins--messaging-warning '(:sessions [])))
  (should (string-prefix-p "Messaging stopped"
                           (goblins--messaging-warning
                            '(:messaging (:audit_failed t :raid_audit_failed t)))))
  (goblins-test--raid-sidebar
    (with-current-buffer source
      (setq goblins--snapshot
            (plist-put goblins--snapshot :messaging '(:audit_failed :false
                                                      :raid_audit_failed t))))
    (let ((page (goblins--raid-buffer source "crew")))
      (unwind-protect
          (with-current-buffer page
            (should (string-match-p "^Raid messages stopped: raid events could not be logged"
                                    (buffer-string))))
        (kill-buffer page)))
    (with-temp-buffer
      (let ((inhibit-read-only t))
        (goblins--insert-messaging-warning (buffer-local-value 'goblins--snapshot source)))
      (should (eq (get-text-property (point-min) 'face) 'goblins-attention)))))

(ert-deftest goblins-raid-page-makes-the-member-at-point-owner ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (let ((page (goblins--raid-buffer source "crew")))
        (unwind-protect
            (with-current-buffer page
              (goto-char (point-min))
              (re-search-forward "session-b (shell)")
              (goblins-raid-set-owner)
              ;; The page's raid ID and generation go with it.
              (should (equal (pop calls)
                             '(raids.set_owner :raid "crew" :session "session-b"
                                               :id "r1" :generation nil)))
              (goto-char (point-min))
              (re-search-forward "session-a (shell)")
              (should-error (goblins-raid-set-owner) :type 'user-error)
              (should-not calls))
          (kill-buffer page))))))

(ert-deftest goblins-raid-owner-prompt-resumes-or-dissolves-as-it-saw-the-raid ()
  (let ((record '(:kind "raid-owner" :id "r9" :state "pending" :package "crew"
                  :preview (:raid "i-raid1" :name "crew" :generation 3
                            :former_owner (:id "s1" :agent_name "chief")
                            :members [(:id "s2" :agent_name "kid" :state "running" :created t)
                                      (:id "s3" :agent_name "gone" :state "stopped")]))))
    (goblins-test--raid-calls calls
      (let (offered)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt choices &rest _)
                     (setq offered (goblins-test--choices choices))
                     (car offered))))
          (goblins-raid-owner-pick 'source record))
        ;; Only running members can own it.
        (should (= (length offered) 1))
        (should (equal (pop calls)
                       '(raids.set_owner :raid "crew" :session "s2" :id "i-raid1" :generation 3))))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
        (goblins-raid-owner-dissolve 'source record)
        (goblins-raid-owner-dissolve 'source record t))
      (should (equal (nreverse calls)
                     '((raids.destroy :raid "crew" :id "i-raid1" :generation 3)
                       (raids.destroy :raid "crew" :id "i-raid1" :generation 3 :stop_members t))))
      (setq calls nil)
      ;; Declining sends nothing; a plain decision is refused.
      (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
        (goblins-raid-owner-dissolve 'source record t))
      (should-not calls)
      (with-temp-buffer
        (setq-local goblins--connection t goblins--subscription "s")
        (should-error (goblins--decide-record record t) :type 'user-error)))))

(ert-deftest goblins-raid-owner-generated-contract-fixtures ()
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer
                     (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :null-object nil))))
    (seq-doseq (case (plist-get fixtures :raid_owner_requests))
      (let* ((record (list :preview (plist-get case :preview)))
             (key (plist-get case :key))
             (expected (plist-get case :params)))
        (goblins-test--raid-calls calls
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt choices &rest _) (caar choices)))
                    ((symbol-function 'y-or-n-p) (lambda (_) t)))
            (if (equal key "o")
                (goblins-raid-owner-pick 'source record)
              (goblins-raid-owner-dissolve 'source record (equal key "k"))))
          (let ((call (car calls)))
            (should (= (length calls) 1))
            (should (eq (car call) (intern (plist-get case :method))))
            (dolist (field '(:raid :id :generation))
              (should (plist-member (cdr call) field))
              (should (equal (plist-get (cdr call) field) (plist-get expected field))))
            (if (equal key "o")
                (progn
                  (should (plist-member (cdr call) :session))
                  (should (equal (plist-get (cdr call) :session) (plist-get expected :session))))
            (should (equal (plist-member (cdr call) :stop_members)
                           (and (equal key "k") '(:stop_members t)))))))))))

(ert-deftest goblins-raid-command-creates-or-joins-around-a-goblin ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (goto-char (point-min))
      (re-search-forward "session-c")
      (beginning-of-line)
      (let (page)
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "fresh"))
                  ((symbol-function 'goblins--raid-buffer)
                   (lambda (_source name) (setq page name) (current-buffer))))
          (call-interactively #'goblins-raid))
        (should (equal (pop calls) '(raids.invite :raid "fresh" :sessions ["session-c"])))
        (should (equal page "fresh")))
      ;; A goblin already in a raid cannot start another.
      (goto-char (point-min))
      (re-search-forward "session-a")
      (beginning-of-line)
      (should-error (call-interactively #'goblins-raid) :type 'user-error)
      ;; Without a goblin in context the choice is among raid-less running ones.
      (let (page asked)
        (goto-char (point-min))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt choices &rest _)
                     (if (string-match-p "around" prompt)
                         (progn (setq asked (goblins-test--choices choices)) (car asked))
                       "crew")))
                  ((symbol-function 'goblins--raid-buffer)
                   (lambda (_source name) (setq page name) (current-buffer))))
          (call-interactively #'goblins-raid))
        (should (equal (length asked) 1))
        (should (string-match-p "session-c" (car asked)))
        (should (equal (pop calls) '(raids.invite :raid "crew" :sessions ["session-c"])))
        (should (equal page "crew"))))))

(ert-deftest goblins-raid-command-uses-the-goblin-buffer ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (let ((terminal (generate-new-buffer " *goblins test terminal*")))
        (unwind-protect
            (with-current-buffer terminal
              (setq-local goblins--session-key (list "/tmp/goblins-test" "daemon-a" "session-c"))
              (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) source))
                        ((symbol-function 'completing-read) (lambda (&rest _) "crew"))
                        ((symbol-function 'goblins--raid-buffer)
                         (lambda (&rest _) (current-buffer))))
                (call-interactively #'goblins-raid))
              (should (equal (pop calls) '(raids.invite :raid "crew" :sessions ["session-c"]))))
          (kill-buffer terminal))))))

(ert-deftest goblins-sidebar-i-invites-the-goblin-to-a-raid-you-pick ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (goto-char (point-min))
      (re-search-forward "session-c")
      (beginning-of-line)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt names &rest _) (should (equal names '("crew"))) "crew")))
        (goblins-sidebar-invite))
      (should (equal (pop calls) '(raids.invite :raid "crew" :sessions ["session-c"])))
      ;; Already in a raid.
      (goto-char (point-min))
      (re-search-forward "session-a")
      (beginning-of-line)
      (should-error (goblins-sidebar-invite) :type 'user-error)
      ;; On a raid heading, pick the goblin instead.
      (goto-char (point-min))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p choices &rest _) (car (goblins-test--choices choices)))))
        (goblins-sidebar-invite))
      (should (equal (pop calls) '(raids.invite :raid "crew" :sessions ["session-c"]))))))

(defvar goblins-test-shadow-mode-map (make-sparse-keymap))
(define-minor-mode goblins-test-shadow-mode
  "A minor mode binding motion-state keys, as evil-snipe or a leader does.")

(ert-deftest goblins-sidebar-keys-win-over-evil-minor-modes ()
  (skip-unless (require 'evil nil t))
  (evil-define-key* 'motion goblins-test-shadow-mode-map
    "t" #'ignore "j" #'ignore (kbd "SPC") #'ignore)
  (with-temp-buffer
    (goblins-sidebar-mode)
    (evil-local-mode 1)
    (goblins-test-shadow-mode 1)
    (evil-normalize-keymaps)
    (should (eq evil-state 'motion))
    ;; The sidebar's own keys win; others still reach Evil and minor modes.
    (should (eq (key-binding "t") #'goblins-sidebar-terminal))
    (should (eq (key-binding "j") #'goblins-sidebar-next))
    (should (eq (key-binding (kbd "SPC")) #'ignore))
    (should (eq (key-binding "gg") #'evil-goto-first-line))
    (should (eq (key-binding "gr") #'goblins-sidebar-refresh))
    ;; Evil's motion state neither drags nor selects a region with the mouse.
    (should (eq (key-binding [mouse-1]) #'goblins-sidebar-click))
    (dolist (key '([down-mouse-1] [drag-mouse-1] [double-mouse-1]))
      (should (eq (key-binding key) #'ignore)))
    (evil-local-mode -1)))

(ert-deftest goblins-sidebar-arrows-move-like-j-and-k-under-evil ()
  (skip-unless (require 'evil nil t))
  (goblins-test--sidebar
      (list (goblins-test--session "chief" :cwd "/p" :agent_state "idle" :inbox 2)
            (goblins-test--session "scout" :cwd "/p" :agent_state "idle"))
    (goblins-test--show-all)
    (evil-local-mode 1)
    (unwind-protect
        (progn
          (goto-char (point-min))
          (search-forward "chief")
          (beginning-of-line)
          ;; Down passes chief's detail lines and the rule, as j does.
          (call-interactively (key-binding (kbd "<down>")))
          (should (looking-at-p "\\s-*› scout"))
          (call-interactively (key-binding (kbd "<up>")))
          (should (looking-at-p "\\s-*› chief")))
      (evil-local-mode -1))))

(ert-deftest goblins-sidebar-returns-to-motion-state-when-selected ()
  (skip-unless (require 'evil nil t))
  (with-temp-buffer
    (goblins-sidebar-mode)
    (evil-local-mode 1)
    (unwind-protect
        (save-window-excursion
          (evil-normal-state)
          ;; Not while another buffer is selected.
          (goblins--sidebar-restore-motion-state)
          (should (eq evil-state 'normal))
          (set-window-buffer (selected-window) (current-buffer))
          (goblins--sidebar-restore-motion-state (selected-window))
          (should (eq evil-state 'motion))
          (should (eq (key-binding "j") #'goblins-sidebar-next)))
      (evil-local-mode -1))))

(defun goblins-test--click (window pos)
  "A left click at POS in WINDOW."
  (list 'mouse-1 (list window pos '(0 . 0) 0)))

(ert-deftest goblins-sidebar-click-acts-like-ret ()
  (goblins-test--sidebar
      (list (goblins-test--session "chief" :cwd "/p" :agent_state "idle" :inbox 2)
            (goblins-test--session "scout" :cwd "/p" :agent_state "idle"))
    (goblins-test--show-all)
    (save-window-excursion
      (set-window-buffer (selected-window) (current-buffer))
      (let (acted)
        (cl-letf (((symbol-function 'goblins-sidebar-dwim)
                   (lambda () (interactive) (push (point) acted))))
          (should (eq (key-binding [mouse-1]) #'goblins-sidebar-click))
          (dolist (key '([down-mouse-1] [drag-mouse-1] [double-mouse-1]))
            (should (eq (key-binding key) #'ignore)))
          (goto-char (point-min))
          (search-forward "chief")
          (let ((name (line-beginning-position))
                (detail (line-end-position 2)))
            ;; A click on a detail line acts there, at its start.
            (goto-char (point-min))
            (goblins-sidebar-click (goblins-test--click (selected-window) detail))
            (should (equal acted (list (save-excursion (goto-char detail)
                                                       (line-beginning-position)))))
            (goblins-sidebar-click (goblins-test--click (selected-window) (+ name 5)))
            (should (eql (car acted) name)))
          ;; A click below the last line does nothing.
          (setq acted nil)
          (goto-char (point-min))
          (goblins-sidebar-click (goblins-test--click (selected-window) (point-max)))
          (should-not acted)
          (should (eql (point) (point-min))))))))

(ert-deftest goblins-sidebar-keys-follow-the-raid-bindings ()
  (with-temp-buffer
    (goblins-sidebar-mode)
    (dolist (binding '(("r" . goblins-raid) ("i" . goblins-sidebar-invite)
                       ("I" . goblins-sidebar-info) ("c" . goblins-sidebar-run)
                       ("C" . goblins-sidebar-run-in-project)
                       ("p" . goblins-sidebar-permissions)))
      (should (eq (key-binding (kbd (car binding))) (cdr binding))))))

(ert-deftest goblins-raid-refusals-do-not-drop-the-connection ()
  (let ((source (generate-new-buffer " *goblins test source*")))
    (unwind-protect
        (with-current-buffer source
          (goblins-status-mode)
          (setq goblins--connection t goblins--subscription "s")
          (cl-letf (((symbol-function 'jsonrpc-request)
                     (lambda (&rest _)
                       (signal 'jsonrpc-error
                               '("request failed" (jsonrpc-error-code . -32009)
                                 (jsonrpc-error-message . "goblin 'x' is already in raid 'y'"))))))
            (let ((err (should-error (goblins--host-call source 'raids.invite nil)
                                     :type 'user-error)))
              (should (string-match-p "already in raid" (cadr err)))))
          (should goblins--connection)
          (setq goblins--connection nil))
      (kill-buffer source))))

;;; Reconnecting and announcing requests

(ert-deftest goblins-reconnects-with-backoff-until-it-succeeds ()
  (goblins-test--buffer
    (let ((goblins-reconnect-delays '(1 3))
          timers connects)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (delay _repeat fn) (push (cons delay fn) timers) (list 'timer delay)))
                ((symbol-function 'cancel-timer) #'ignore)
                ((symbol-function 'goblins--connect-now)
                 (lambda () (push goblins--reconnect-attempt connects)
                   (goblins--fail "Cannot connect"))))
        (goblins--fail "Disconnected")
        (should (string-match-p "reconnecting in 1s (r now)" goblins--notice))
        (should (equal (caar timers) 1))
        (funcall (cdar timers))
        (should (equal connects '(1)))
        (should (equal (caar timers) 3))
        (funcall (cdar timers))
        ;; The last delay repeats.
        (should (equal (caar timers) 3))
        (should (equal connects '(2 1)))
        ;; A manual refresh starts the count again.
        (cl-letf (((symbol-function 'goblins--connect-now) (lambda () nil)))
          (goblins-refresh))
        (should (= goblins--reconnect-attempt 0))))))

(ert-deftest goblins-reconnect-gives-up-without-delays-and-stops-when-killed ()
  (goblins-test--buffer
    (let ((goblins-reconnect-delays nil))
      (goblins--fail "Disconnected")
      (should-not goblins--reconnect-timer)
      (should (string-match-p "r to reconnect" goblins--notice))))
  ;; Not `with-temp-buffer': its buffers skip `kill-buffer-hook'.
  (let ((goblins-reconnect-delays '(60))
        (buffer (generate-new-buffer " *goblins test status*"))
        timer)
    (with-current-buffer buffer
      (goblins-status-mode)
      (setq goblins--directory "/tmp/goblins-test")
      (goblins--fail "Disconnected")
      (setq timer goblins--reconnect-timer)
      (should (timerp timer)))
    (kill-buffer buffer)
    (should-not (memq timer timer-list))))

(ert-deftest goblins-request-hook-announces-each-new-pending-request-once ()
  (goblins-test--buffer
    (let (announced)
      (let ((goblins-request-hook (list (lambda (r) (push (plist-get r :id) announced)))))
        (setq goblins--seen-requests 'unset)
        ;; The first snapshot is the baseline.
        (goblins--note-requests)
        (should-not announced)
        (setq goblins--snapshot (goblins-test--snapshot (goblins-test--request "a")
                                                        (goblins-test--request "b")))
        (goblins--note-requests)
        (should (equal announced '("b")))
        (goblins--note-requests)
        (should (equal announced '("b")))
        ;; A failing hook function does not break the stream.
        (let ((goblins-request-hook (list (lambda (_) (error "Boom")))))
          (setq goblins--snapshot (goblins-test--snapshot (goblins-test--request "c")))
          (goblins--note-requests))))))

;;; Sidebar additions

(ert-deftest goblins-sidebar-hides-finished-goblins ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one")
                               (goblins-test--session "session-b" :cwd "/p/two" :state "stopped")
                               (goblins-test--session "session-c" :cwd "/p/two" :state "failed"))
    (should-not (string-match-p "session-b\\|session-c\\|/p/two" (buffer-string)))
    (let ((goblins-sidebar-show-finished t))
      (goblins--sidebar-render)
      (should (string-match-p "session-b" (buffer-string))))
    (with-current-buffer source
      (setq goblins--snapshot (plist-put goblins--snapshot :sessions
                                         (vector (goblins-test--session "session-b" :state "stopped")))))
    (goblins--sidebar-render)
    (should (string-match-p "No running goblins" (buffer-string)))))

(defconst goblins-test--fold-sessions
  (list (goblins-test--session "session-a" :cwd "/p" :agent_state "idle" :inbox 1
                               :raid '(:id "r1" :name "zeta" :role "lead"))
        (goblins-test--session "session-c" :cwd "/p" :agent_state "working"
                               :raid '(:id "r1" :name "zeta"))
        (goblins-test--session "session-b" :cwd "/q" :agent_state "idle")
        ;; The raid spans two directories, so each has its own heading.
        (goblins-test--session "session-d" :cwd "/r" :agent_state "idle"
                               :raid '(:id "r1" :name "zeta"))))

(ert-deftest goblins-sidebar-folds-goblins-until-tab-unfolds-one ()
  (goblins-test--sidebar goblins-test--fold-sessions
    ;; By default each goblin keeps its name, its pending requests and its
    ;; shells; headings stay open.
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⚔ zeta !1\n  ▾ /p/ !1\n"
                           (goblins-test--row "    › session-a (lead)" "✉1 ○")
                           "      ! hello (package)\n"
                           (goblins-test--row "    › session-c" "◐")
                           "\n  ▾ /r/\n" (goblins-test--row "    › session-d" "○")
                           "\n▾ /q/\n"
                           (goblins-test--row "  › session-b" "○"))))
    ;; TAB on a goblin unfolds it alone, and point stays on it.
    (goto-char (point-min))
    (re-search-forward "session-a")
    (goblins-sidebar-fold)
    (should (equal (get-text-property (point) 'goblins-id) "session-a"))
    ;; Rules mark where its block starts and ends.
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⚔ zeta !1\n  ▾ /p/ !1\n    › session-a (lead)\n      shell\n"
                           "      ○ idle\n      ! hello (package)\n      ✉ 1 message\n"
                           (goblins-test--row "    › session-c" "◐")
                           "\n  ▾ /r/\n" (goblins-test--row "    › session-d" "○")
                           "\n▾ /q/\n" (goblins-test--row "  › session-b" "○"))))
    ;; TAB on one of its detail lines folds it again.
    (re-search-forward "✉ 1 message")
    (goblins-sidebar-fold)
    (should (equal (get-text-property (point) 'goblins-id) "session-a"))
    (should-not (string-match-p "✉ 1 message" (buffer-string)))
    ;; TAB on a heading folds the group; point stays on the heading.
    (goto-char (point-min))
    (goblins-sidebar-fold)
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r1")))
    (should (string-match-p "\\`▸ ⚔ zeta !1\n▾ /q/" (goblins-test--sidebar-plain)))))

(ert-deftest goblins-sidebar-cycles-views-like-org ()
  (goblins-test--sidebar goblins-test--fold-sessions
    (goto-char (point-min))
    (re-search-forward "session-c")
    (goblins-sidebar-fold)
    (should (string-match-p "◐ working" (buffer-string)))
    ;; Show all: every goblin unfolded; the TAB above is forgotten.
    (goblins-sidebar-cycle)
    (should (eq goblins--sidebar-view 'all))
    (should-not goblins--sidebar-toggled)
    (should (string-match-p "○ idle" (buffer-string)))
    (should (string-match-p "◐ working" (buffer-string)))
    ;; Overview: headings only, and point moves to the heading holding it.
    (goblins-sidebar-cycle)
    (should (equal (goblins-test--sidebar-plain) "▸ ⚔ zeta !1\n▸ /q/\n"))
    (should (equal (get-text-property (point) 'goblins-group) '(raid "r1")))
    ;; TAB on a raid in the overview shows its directories, still folded.
    (goblins-sidebar-fold)
    (should (equal (goblins-test--sidebar-plain) "▾ ⚔ zeta !1\n  ▸ /p/ !1\n  ▸ /r/\n▸ /q/\n"))
    ;; Contents again: goblins folded, headings open.
    (goblins-sidebar-cycle)
    (should (eq goblins--sidebar-view 'contents))
    (should (string-match-p "▾ /p/ !1\n    › session-a (lead) +✉1 ○\n      ! hello"
                            (goblins-test--sidebar-plain)))
    (should-not (string-match-p "◐ working" (buffer-string)))
    (should (eq (key-binding (kbd "<backtab>")) #'goblins-sidebar-cycle))
    ;; Half the room below each line, half above it, none around rules.
    (should (equal line-spacing (/ goblins-sidebar-line-spacing 2.0)))
    (goto-char (point-min))
    (should (equal (get-text-property (line-end-position) 'line-height)
                   (1+ (/ goblins-sidebar-line-spacing 2.0))))))

(ert-deftest goblins-sidebar-folding-keeps-point-on-what-stays ()
  (goblins-test--sidebar goblins-test--fold-sessions
    (let ((shell (goblins-test--shell "session-a" 1)))
      (unwind-protect
          (progn
            (goblins--sidebar-render)
            ;; TAB on a shell unfolds its goblin and stays on the shell.
            (goto-char (goblins--sidebar-find (cons 'terminal shell)))
            (goblins-sidebar-fold)
            (should (string-match-p "○ idle" (buffer-string)))
            (should (eq (get-text-property (point) 'goblins-terminal) shell))
            ;; A directory heading the overview hides gives way to its raid.
            (goblins-sidebar-cycle)
            (goto-char (goblins--sidebar-find '(group dir "r1" "/p")))
            (goblins-sidebar-cycle)
            (should (eq goblins--sidebar-view 'overview))
            (should (equal (get-text-property (point) 'goblins-group) '(raid "r1"))))
        (kill-buffer shell)))))

(ert-deftest goblins-sidebar-starts-from-the-initial-view ()
  (let ((goblins-sidebar-initial-view 'overview))
    (goblins-test--sidebar goblins-test--fold-sessions
      (should (equal (goblins-test--sidebar-plain) "▸ ⚔ zeta !1\n▸ /q/\n"))
      ;; n reaches a waiting goblin from the overview, opening its groups only.
      (goto-char (point-min))
      (goblins-sidebar-next-pending)
      (should (equal (get-text-property (point) 'goblins-id) "session-a"))
      (should (equal (goblins-test--sidebar-plain)
                     (concat "▾ ⚔ zeta !1\n  ▾ /p/ !1\n"
                             (goblins-test--row "    › session-a (lead)" "✉1 ○")
                             "      ! hello (package)\n"
                             (goblins-test--row "    › session-c" "◐")
                             "\n  ▸ /r/\n▸ /q/\n"))))))

(ert-deftest goblins-sidebar-folds-last-until-the-workspace-quits ()
  (goblins-test--sidebar goblins-test--fold-sessions
    (goto-char (point-min))
    (goblins-sidebar-cycle)
    (goblins-sidebar-fold)
    ;; Redraws, as g r and every new snapshot cause, keep them.
    (goblins--sidebar-render)
    (should (eq goblins--sidebar-view 'all))
    (should (equal goblins--sidebar-toggled '((raid "r1"))))
    ;; Showing the same server again keeps them; another server starts afresh.
    (rename-buffer goblins--sidebar-buffer-name)
    (should (eq (goblins--sidebar-buffer source) sidebar))
    (should (eq goblins--sidebar-view 'all))
    (let ((other (generate-new-buffer " *goblins test other source*")))
      (unwind-protect
          (progn
            (with-current-buffer other
              (goblins-status-mode)
              (setq goblins--directory "/tmp/goblins-other"))
            (goblins--sidebar-buffer other)
            (should (eq goblins--sidebar-view 'contents))
            (should-not goblins--sidebar-toggled))
        (kill-buffer other)))
    ;; Quitting kills the sidebar even when the quit function keeps it, so
    ;; the next one starts afresh.
    (goblins--sidebar-buffer source)
    (goblins-sidebar-cycle)
    (cl-letf (((symbol-function 'goblins--remember-buffers) #'ignore))
      (let ((goblins-workspace-quit-function #'ignore))
        (goblins-workspace-quit)))
    (should-not (buffer-live-p sidebar))
    (with-current-buffer (goblins--sidebar-buffer source)
      (should (eq goblins--sidebar-view 'contents))
      (kill-buffer))))

(ert-deftest goblins-sidebar-stops-only-the-goblin-at-point ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
        (goto-char (point-min))
        (re-search-forward "session-c")
        (goblins-sidebar-stop)
        (should (equal (pop calls) '(sessions.stop :session "session-c")))
        ;; Declining sends nothing.
        (cl-letf (((symbol-function 'y-or-n-p) #'ignore))
          (goblins-sidebar-stop))
        (should-not calls)))))

(ert-deftest goblins-sidebar-and-raid-page-dissolve-raids ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
        (goto-char (point-min))
        (goblins-sidebar-destroy-raid)
        (should (equal (pop calls) '(raids.destroy :raid "crew" :id "r1")))
        (forward-line 1)
        (should-error (goblins-sidebar-destroy-raid) :type 'user-error)
        (with-current-buffer (goblins--raid-buffer source "crew")
          (goblins-raid-destroy)
          (should (equal (pop calls) '(raids.destroy :raid "crew" :id "r1")))
          (kill-buffer))))))

(ert-deftest goblins-dissolving-a-raid-names-the-raid-that-was-confirmed ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :raids
                         [(:id "r1" :name "crew" :owner "session-a" :generation 2 :members [])])))
      ;; While you decide, the raid is replaced by another of the same name:
      ;; the call still names the one you confirmed, so the daemon refuses it.
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (_)
                   (with-current-buffer source
                     (setq goblins--snapshot
                           (plist-put goblins--snapshot :raids
                                      [(:id "r2" :name "crew" :owner "session-b" :generation 0
                                        :members [])])))
                   t)))
        (goblins-destroy-raid source "crew" t))
      (should (equal (pop calls)
                     '(raids.destroy :raid "crew" :id "r1" :generation 2 :stop_members t)))
      (should-error (goblins-destroy-raid source "absent") :type 'user-error)
      (should-not calls))))

(ert-deftest goblins-raid-page-sets-roles-and-marks-emacs-terminals ()
  (goblins-test--raid-sidebar
    (goblins-test--raid-calls calls
      (let ((terminal (generate-new-buffer " *goblins test terminal*"))
            (goblins--terminal-buffers (make-hash-table :test #'equal)))
        (puthash (list "/tmp/goblins-test" "daemon-a" "session-b") terminal goblins--terminal-buffers)
        (unwind-protect
            (with-current-buffer (goblins--raid-buffer source "crew")
              (should (string-match-p "session-b (shell)  reviewer  /p/one  \\[term\\]"
                                      (buffer-string)))
              (should-not (string-match-p "session-a[^\n]*\\[term\\]" (buffer-string)))
              (goto-char (point-min))
              (re-search-forward "session-b (shell)")
              (cl-letf (((symbol-function 'read-string)
                         (lambda (_prompt initial &rest _) (should (equal initial "reviewer")) "lead")))
                (goblins-raid-set-role))
              (should (equal (pop calls)
                             '(raids.set_role :raid "crew" :session "session-b" :role "lead")))
              (cl-letf (((symbol-function 'read-string) (lambda (&rest _) " ")))
                (should-error (goblins-raid-set-role) :type 'user-error))
              (re-search-forward "session-c")
              (should-error (goblins-raid-set-role) :type 'user-error)
              (kill-buffer))
          (kill-buffer terminal))))))

(ert-deftest goblins-help-lists-the-keys ()
  (with-temp-buffer
    (goblins-sidebar-mode)
    (should (eq (key-binding (kbd "?")) #'goblins-sidebar-help))
    (save-window-excursion (goblins-sidebar-help))
    (with-current-buffer "*Goblins Keys*"
      (should (string-match-p "previous goblin waiting for a decision" (buffer-string)))
      (should (string-match-p "dissolve" (buffer-string))))
    (save-window-excursion (goblins-raid-help))
    (with-current-buffer "*Goblins Keys*"
      (should (string-match-p "set the member's role" (buffer-string)))
      (kill-buffer))))

;;; Completion: commands on a chosen goblin, Embark, Marginalia, Consult

(defmacro goblins-test--terminals (sessions &rest body)
  "Run BODY in `goblins-test--sidebar' over SESSIONS, with an agent terminal
for session-a, `terminal', and an unrelated buffer, `other'."
  (declare (indent 1))
  `(goblins-test--sidebar ,sessions
     (let ((goblins--terminal-buffers (make-hash-table :test #'equal))
           (terminal (generate-new-buffer "*Goblin: session-a*"))
           (other (generate-new-buffer " *not a goblin*")))
       (unwind-protect
           (progn
             (with-current-buffer terminal
               (setq-local goblins--session-key (list "/tmp/goblins-test" "daemon-a" "session-a")))
             (puthash (list "/tmp/goblins-test" "daemon-a" "session-a") terminal
                      goblins--terminal-buffers)
             (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) source))
                       ((symbol-function 'goblins--connect) (lambda (&optional _) source)))
               ,@body))
         (kill-buffer terminal)
         (kill-buffer other)))))

(ert-deftest goblins-commands-act-on-a-chosen-goblin ()
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let (shown)
      (cl-letf (((symbol-function 'goblins--display-main) (lambda (b) (setq shown b)))
                ((symbol-function 'completing-read) (lambda (&rest _) "session-b")))
        (call-interactively #'goblins-goblin-info)
        (should (eq shown (get-buffer goblins--info-buffer-name)))
        (should (equal (buffer-local-value 'goblins--view-session shown) "session-b")))
      ;; An agent terminal's buffer name chooses its goblin, as an Embark
      ;; action on that buffer injects it; the table accepts it unlisted.
      (cl-letf (((symbol-function 'goblins--display-main) (lambda (b) (setq shown b)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (should (test-completion (buffer-name terminal) table))
                   (should-not (member (buffer-name terminal) (goblins-test--choices table)))
                   (should-not (test-completion (buffer-name other) table))
                   (buffer-name terminal))))
        (call-interactively #'goblins-goblin-permissions)
        (should (equal (buffer-local-value 'goblins--view-session shown) "session-a"))))))

(ert-deftest goblins-requests-choose-among-pending-requests ()
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (with-current-buffer source
      (setq goblins--snapshot
            (plist-put goblins--snapshot :permissions
                       (vector (goblins-test--request-in "x" "session-a" "pending" "jq")
                               (goblins-test--request-in "y" "session-b" "pending" "git")
                               (goblins-test--request-in "z" "session-b" "denied" "curl")
                               (goblins-test--request-in "w" "session-b" "pending" "git")))))
    (let (offered decided opened shown)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let* ((metadata (completion-metadata "" table nil))
                          (choices (goblins-test--choices table)))
                     (should (eq (completion-metadata-get metadata 'category) 'goblins-request))
                     (setq offered (mapcar #'substring-no-properties choices))
                     (should (string-match-p "package +because"
                                             (substring-no-properties
                                              (funcall (completion-metadata-get
                                                        metadata 'annotation-function)
                                                       (cadr choices)))))
                     (cadr choices))))
                ((symbol-function 'goblins--decide-record)
                 (lambda (record approved &optional _shown) (setq decided (list (plist-get record :id) approved))))
                ((symbol-function 'goblins-open-session)
                 (lambda (src id) (setq opened (list src id))))
                ((symbol-function 'goblins--display-main) (lambda (b) (setq shown b))))
        (call-interactively #'goblins-requests)
        ;; Alike requests are numbered apart.
        (should (equal offered '("session-a: jq" "session-b: git" "session-b: git <2>")))
        ;; The goblin's requests, that one focused.
        (with-current-buffer shown
          (should (equal goblins--view-session "session-b"))
          (should (equal (oref (magit-current-section) value) "y")))
        (call-interactively #'goblins-request-deny)
        (should (equal decided '("y" nil)))
        (call-interactively #'goblins-request-accept)
        (should (equal decided '("y" t)))
        (call-interactively #'goblins-request-goblin)
        (should (equal opened (list source "session-b")))))))

(defun goblins-test--record (id agent &rest props)
  (append props (list :id id :agent_name agent :configuration "claude" :cwd "/tmp"
                      :sessions (vector (concat "goblin-" id)) :updated (* 1000 (- (float-time) 7200))
                      :packages '(:approved ["cowsay"] :denied []) :running :json-false)))

(defconst goblins-test--records
  (list (goblins-test--record "aaaaaaaa" "nikka" :variables '(:session_id "c-1" :session_name "Fix tests"))
        (goblins-test--record "bbbbbbbb" "gribble" :running t)
        (goblins-test--record "cccccccc" "nikka" :variables '(:session_name "Fix tests")
                              :cwd "/nonexistent/goblins" :docker_enabled t
                              :skipped [(:name "jq" :reason "gone")])
        (goblins-test--record "dddddddd" "zorg"))
  "Newest first, as `history.list' gives them; gribble's runs now.")

(ert-deftest goblins-resume-chooses-among-recorded-conversations ()
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p"))
    (let (offered annotation calls opened)
      (cl-letf (((symbol-function 'goblins--host-call)
                 (lambda (_source method params)
                   (push (cons method params) calls)
                   (pcase method
                     ('history.list (list :records (vconcat goblins-test--records)))
                     ('sessions.start (list :session "new-1" :agent_name "nikka")))))
                ((symbol-function 'goblins--require-ghostel) #'ignore)
                ((symbol-function 'goblins--configurations)
                 (lambda (daemon)
                   ;; Those of the daemon the record is on.
                   (should (equal daemon "/tmp/goblins-test"))
                   '(:configuration "/m.json" :names ("claude"))))
                ((symbol-function 'goblins--open-terminal)
                 (lambda (session agent cwd &optional _) (setq opened (list session agent cwd))))
                ((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let* ((metadata (completion-metadata "" table nil))
                          (choices (goblins-test--choices table)))
                     (should (eq (completion-metadata-get metadata 'category) 'goblins-record))
                     ;; Newest first, whatever the completion UI would sort.
                     (should (eq (completion-metadata-get metadata 'display-sort-function) #'identity))
                     (setq offered (mapcar #'substring-no-properties choices)
                           annotation (substring-no-properties
                                       (funcall (completion-metadata-get metadata 'annotation-function)
                                                (cadr choices))))
                     ;; Any id `goblins resume' takes matches, unlisted.
                     (dolist (id '("aaaaaaaa" "goblin-dddddddd" "c-1"))
                       (should (test-completion id table)))
                     (should-not (test-completion "zzzzzzzz" table))
                     (cadr choices)))))
        (call-interactively #'goblins-resume)
        ;; Running conversations are left out; alike ones get their record id.
        (should (equal offered '("nikka: Fix tests <aaaaaaaa>" "nikka: Fix tests <cccccccc>" "zorg")))
        (should (string-match-p
                 "cccccccc +2h +claude +/nonexistent/goblins +docker +\\+cowsay +skipped jq" annotation))
        (should (equal (cdr (assq 'sessions.start calls))
                       (list :key (plist-get (cdr (assq 'sessions.start calls)) :key)
                             :configuration "/m.json" :recreate "cccccccc" :rows 24 :cols 80)))
        (should (equal opened '("new-1" "nikka" "/nonexistent/goblins/")))
        ;; Once started, what was skipped is reported, once.
        (with-current-buffer source
          (should (equal goblins--resuming '("new-1")))
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vector (goblins-test--session "new-1" :agent_name "nikka" :state "starting"))))
          (goblins--report-resumed)
          (should (equal goblins--resuming '("new-1")))
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vector (goblins-test--session
                                    "new-1" :agent_name "nikka" :recreated_from "cccccccc"
                                    :skipped [(:name "cowsay" :reason "no longer a package")]
                                    :detail "resumed in a fresh conversation: no session_id"))))
          (let (said)
            (cl-letf (((symbol-function 'message) (lambda (_f text) (setq said text))))
              (goblins--report-resumed))
            (should (equal said (concat "Resumed nikka (cccccccc); skipped cowsay (no longer a package); "
                                        "resumed in a fresh conversation: no session_id"))))
          (should-not goblins--resuming)))
      ;; A typed id resumes its record too; with nothing to resume, say so.
      (cl-letf (((symbol-function 'goblins--host-call)
                 (lambda (_source method _params)
                   (when (eq method 'history.list)
                     (list :records (vconcat goblins-test--records)))))
                ((symbol-function 'completing-read) (lambda (&rest _) "goblin-dddddddd")))
        (should (equal (plist-get (cadr (goblins--choose-record "Resume: ")) :id) "dddddddd")))
      (cl-letf (((symbol-function 'goblins--host-call)
                 (lambda (&rest _) (list :records (vector (nth 1 goblins-test--records))))))
        (should-error (goblins--choose-record "Resume: ") :type 'user-error)))))

(ert-deftest goblins-resume-records-are-embark-and-marginalia-targets ()
  (skip-unless (and (require 'embark nil t) (require 'marginalia nil t)))
  (require 'goblins-completion)
  (should (equal (alist-get 'goblins-record embark-keymap-alist) '(goblins-embark-record-map)))
  (should (eq (lookup-key goblins-embark-record-map (kbd "RET")) #'goblins-resume))
  (should (eq (lookup-key goblins-embark-record-map "w") #'embark-copy-as-kill))
  (let ((annotators (alist-get 'goblins-record (if (boundp 'marginalia-annotators)
                                                    marginalia-annotators
                                                  marginalia-annotator-registry))))
    (should (equal annotators '(goblins-marginalia-annotate-record none)))
    (let* ((candidate (car (goblins--record-candidates (list (nth 3 goblins-test--records)))))
           (text (goblins-marginalia-annotate-record candidate)))
      (should (eq (get-text-property 0 'marginalia--align text) t))
      (should (string-match-p "dddddddd +2h +claude +/tmp +\\+cowsay" (substring-no-properties text)))
      ;; Without its property, while the record is read, the candidate is looked up.
      (let ((goblins--resume-records (list (cons "zorg" (nth 3 goblins-test--records)))))
        (should (goblins-marginalia-annotate-record "zorg")))
      (should-not (goblins-marginalia-annotate-record "zorg")))))

(ert-deftest goblins-embark-acts-on-goblins-and-their-terminals ()
  (skip-unless (require 'embark nil t))
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p"))
    (should (equal (alist-get 'goblins-goblin embark-keymap-alist) '(goblins-embark-goblin-map)))
    (should (equal (alist-get 'goblins-terminal embark-keymap-alist)
                   '(goblins-embark-terminal-map)))
    ;; A goblin's terminal among buffers is a goblins-terminal target, in
    ;; switch-to-buffer and in consult-buffer alike; other buffers stay buffers.
    (should (equal (funcall (alist-get 'buffer embark-transformer-alist)
                            'buffer (buffer-name terminal))
                   (cons 'goblins-terminal (buffer-name terminal))))
    (should (equal (funcall (alist-get 'buffer embark-transformer-alist)
                            'buffer (buffer-name other))
                   (cons 'buffer (buffer-name other))))
    (should (equal (funcall (alist-get 'multi-category embark-transformer-alist)
                            'multi-category
                            (propertize (buffer-name terminal)
                                        'multi-category (cons 'buffer terminal)))
                   (cons 'goblins-terminal (buffer-name terminal))))
    ;; Goblin actions, and on terminals Embark's buffer actions as well.
    (should (eq (lookup-key goblins-embark-goblin-map (kbd "RET")) #'goblins-goblin-show))
    (should (eq (lookup-key goblins-embark-goblin-map "W") #'goblins-show-in-workspace))
    (should (eq (lookup-key goblins-embark-terminal-map "p") #'goblins-goblin-permissions))
    (should (eq (lookup-key goblins-embark-terminal-map "W") #'goblins-show-in-workspace))
    (should (eq (lookup-key goblins-embark-terminal-map "k") #'kill-buffer))
    (should (eq (lookup-key goblins-embark-terminal-map "w") #'embark-copy-as-kill))
    ;; Requests: accept, deny, their goblin.
    (should (equal (alist-get 'goblins-request embark-keymap-alist) '(goblins-embark-request-map)))
    (should (eq (lookup-key goblins-embark-request-map "a") #'goblins-request-accept))
    (should (eq (lookup-key goblins-embark-request-map "d") #'goblins-request-deny))
    (should (eq (lookup-key goblins-embark-request-map "g") #'goblins-request-goblin))))

(ert-deftest goblins-marginalia-describes-agent-terminals-like-goblins ()
  (skip-unless (require 'marginalia nil t))
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p" :agent_state "idle"))
    (let ((annotate (car (alist-get 'buffer (if (boundp 'marginalia-annotators)
                                                 marginalia-annotators
                                               marginalia-annotator-registry)))))
      (should (eq annotate #'goblins-marginalia-annotate-buffer))
      (should (string-match-p "shell +○ idle +/p !1 \\[term\\]"
                              (substring-no-properties (funcall annotate (buffer-name terminal)))))
      (should (string-match-p "shell +○ idle"
                              (substring-no-properties (funcall annotate terminal))))
      (should-not (string-match-p "○ idle" (or (funcall annotate (buffer-name other)) ""))))))

(ert-deftest goblins-switch-with-consult-lists-terminals-and-other-goblins ()
  (skip-unless (require 'consult nil t))
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p")
                                 (goblins-test--session "session-c" :state "stopped"))
    (let (sources opened)
      (cl-letf (((symbol-function 'consult-buffer) (lambda (s) (setq sources s)))
                ((symbol-function 'goblins-open-session)
                 (lambda (src id) (setq opened (list src id)))))
        (goblins-switch)
        (let ((terminals (car sources))
              (others (cadr sources)))
          (should (equal (mapcar (lambda (s) (plist-get s :narrow)) sources) '(?t ?a)))
          (should (equal (funcall (plist-get terminals :items))
                         (list (cons (buffer-name terminal) terminal))))
          (should (string-match-p "/p" (funcall (plist-get terminals :annotate) terminal)))
          (funcall (plist-get terminals :action) terminal)
          (should (equal opened (list source "session-a")))
          ;; Running goblins without a terminal, in the goblin category.
          (should (eq (plist-get others :category) 'goblins-goblin))
          (let ((items (funcall (plist-get others :items))))
            (should (equal items '("session-b")))
            (funcall (plist-get others :action) (car items)))
          (should (equal opened (list source "session-b"))))))))

(ert-deftest goblins-consult-buffer-narrows-to-agent-terminals ()
  (skip-unless (require 'consult nil t))
  (goblins-test--terminals (list (goblins-test--session "session-a" :cwd "/p"))
    (should (memq 'goblins-consult-source consult-buffer-sources))
    (should (eq (plist-get goblins-consult-source :narrow) ?g))
    (should (plist-get goblins-consult-source :hidden))
    (should (equal (funcall (plist-get goblins-consult-source :items))
                   (list (cons (buffer-name terminal) terminal))))))

;;; Switching and attention

(ert-deftest goblins-switch-chooses-among-running-goblins ()
  (goblins-test--raid-sidebar
    (let (offered category annotation opened (goblins-switch-use-consult nil))
      (cl-letf (((symbol-function 'goblins--connect) (lambda (&optional _) source))
                ((symbol-function 'goblins-open-session)
                 (lambda (src id) (setq opened (list src id))))
                ((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let ((choices (goblins-test--choices table)))
                     (setq offered choices
                           category (completion-metadata-get
                                     (completion-metadata "" table nil) 'category)
                           annotation (funcall (completion-metadata-get
                                                (completion-metadata "" table nil)
                                                'annotation-function)
                                               (car (member "session-a" choices)))))
                   "session-a")))
        (goblins-switch))
      (should (equal (sort offered #'string<) '("session-a" "session-b" "session-c")))
      (should (eq category 'goblins-goblin))
      (should (string-match-p "shell.*raid crew.*/p/one !1" annotation))
      (should (equal opened (list source "session-a"))))))

(ert-deftest goblins-goblin-candidates-describe-each-goblin ()
  (goblins-test--sidebar
      (list (goblins-test--session "session-a" :cwd "/p" :name "claude" :agent_state "waiting-input"
                                   :inbox 2 :raid '(:id "r1" :name "crew"))
            (goblins-test--session "session-b" :cwd "/q" :agent_state "idle")
            (goblins-test--session "session-c" :state "stopped"))
    (let ((goblins--terminal-buffers (make-hash-table :test #'equal))
          (terminal (generate-new-buffer " *agent a*")))
      (unwind-protect
          (progn
            (puthash (list "/tmp/goblins-test" "daemon-a" "session-a") terminal
                     goblins--terminal-buffers)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt table &rest _)
                         (let* ((metadata (completion-metadata "" table nil))
                                (annotate (completion-metadata-get metadata 'annotation-function)))
                           (should (eq (completion-metadata-get metadata 'category) 'goblins-goblin))
                           (should (equal (goblins-test--choices table) '("session-a" "session-b")))
                           (should (string-match-p
                                    "claude +◆ needs input +raid crew +/p !1 ✉2 \\[term\\]"
                                    (substring-no-properties
                                     (funcall annotate (car (goblins-test--choices table))))))
                           (should (string-match-p
                                    "shell +○ idle +/q$"
                                    (substring-no-properties
                                     (funcall annotate (cadr (goblins-test--choices table))))))
                           "session-b"))))
              (should (equal (goblins--read-goblin "Goblin: " source) (cons source "session-b")))))
        (kill-buffer terminal)))))

(ert-deftest goblins-attention-mode-counts-and-announces-requests ()
  (goblins-test--buffer
    (let ((global-mode-string nil) announced)
      (unwind-protect
          (let ((goblins-attention-notify-function (lambda (r) (push (plist-get r :id) announced))))
            (goblins-attention-mode 1)
            (should (memq 'goblins--mode-line-string global-mode-string))
            (should (string-match-p "Goblins!1" goblins--mode-line-string))
            (setq goblins--seen-requests nil)
            (setq goblins--snapshot (goblins-test--snapshot (goblins-test--request "a")
                                                            (goblins-test--request "b")))
            (goblins--note-requests)
            (goblins--render)
            (should (equal (sort announced #'string<) '("a" "b")))
            (should (string-match-p "Goblins!2" goblins--mode-line-string))
            (setq goblins--snapshot (goblins-test--snapshot))
            (goblins--render)
            (should (equal goblins--mode-line-string "")))
        (goblins-attention-mode -1))
      (should-not (memq 'goblins--mode-line-string global-mode-string)))))

(ert-deftest goblins-attention-mode-counts-and-announces-agent-prompts ()
  (goblins-test--buffer
    (let ((global-mode-string nil) announced
          (waiting (lambda (&rest states)
                     (let ((snapshot (goblins-test--snapshot (goblins-test--request "a"))))
                       (plist-put snapshot :sessions
                                  (vconcat (seq-map-indexed
                                            (lambda (state i)
                                              (goblins-test--session (format "s%d" i) :agent_state state))
                                            states)))))))
      (unwind-protect
          (let ((goblins-attention-approval-function (lambda (s) (push (plist-get s :id) announced))))
            (goblins-attention-mode 1)
            ;; Goblins already waiting when Emacs connects are counted, not announced.
            (setq goblins--seen-approvals 'unset
                  goblins--snapshot (funcall waiting "waiting-approval" "working"))
            (goblins--note-requests)
            (goblins--render)
            (should-not announced)
            (should (string-match-p "Goblins!2" goblins--mode-line-string))
            ;; A new prompt is announced once; waiting for input is neither.
            (setq goblins--snapshot (funcall waiting "waiting-approval" "waiting-approval" "waiting-input"))
            (goblins--note-requests)
            (goblins--note-requests)
            (goblins--render)
            (should (equal announced '("s1")))
            (should (string-match-p "Goblins!3" goblins--mode-line-string))
            ;; Waiting again after answering is a new prompt.
            (setq goblins--snapshot (funcall waiting "working" "waiting-approval"))
            (goblins--note-requests)
            (setq goblins--snapshot (funcall waiting "waiting-approval" "waiting-approval"))
            (goblins--note-requests)
            (should (equal announced '("s0" "s1"))))
        (goblins-attention-mode -1)))))

(ert-deftest goblins-notify-uses-desktop-notifications-or-the-echo-area ()
  ;; Loaded first, so it does not replace the stand-ins below.
  (require 'notifications nil t)
  (dolist (capabilities '((:body :body-markup) (:body)))
    (let (shown clicked)
      (cl-letf (((symbol-function 'notifications-get-capabilities) (lambda (&rest _) capabilities))
                ((symbol-function 'notifications-notify)
                 (lambda (&rest params) (setq shown params) 1)))
        (goblins--notify "Goblins: snikk asks for a && b" "a & <b>"
                         (lambda () (setq clicked t)))
        ;; The title is never markup; the body only where the server reads it.
        (should (equal (plist-get shown :title) "Goblins: snikk asks for a && b"))
        (should (equal (plist-get shown :body)
                       (if (memq :body-markup capabilities) "a &amp; &lt;b&gt;" "a & <b>")))
        (funcall (plist-get shown :on-action) 1 "default")
        (should clicked))))
  (dolist (failing '(notifications-notify notifications-get-capabilities))
    (cl-letf (((symbol-function 'notifications-get-capabilities)
               (lambda (&rest _)
                 (when (eq failing 'notifications-get-capabilities)
                   (error "No D-Bus"))))
              ((symbol-function 'notifications-notify)
               (lambda (&rest _)
                 (if (eq failing 'notifications-notify)
                     (error "No D-Bus")
                   1))))
      (should (equal (goblins--notify "Goblins: snikk needs your approval" "body" #'ignore)
                     "Goblins: snikk needs your approval — body")))))

(ert-deftest goblins-announcements-that-wait-do-not-repeat ()
  "A hook that processes events meanwhile, as a desktop notification does,
sees the new baseline: neither the same nor a newer snapshot repeats one."
  (goblins-test--buffer
    (let ((goblins--seen-approvals nil) (goblins--seen-requests nil)
          approvals requests nested)
      (setq goblins--snapshot
            (list :permissions (vector (goblins-test--request "a"))
                  :sessions (vector (goblins-test--session "s" :agent_state "waiting-approval"))))
      (let ((goblins-approval-hook
             (list (lambda (session)
                     (push (plist-get session :id) approvals)
                     (unless nested
                       (setq nested t)
                       ;; Unchanged, then a newer snapshot with one more.
                       (goblins--note-requests)
                       (setq goblins--snapshot
                             (list :permissions (vector (goblins-test--request "a")
                                                        (goblins-test--request "b"))
                                   :sessions (vector (goblins-test--session "s" :agent_state "waiting-approval")
                                                     (goblins-test--session "t" :agent_state "waiting-approval"))))
                       (goblins--note-requests)))))
            (goblins-request-hook (list (lambda (r) (push (plist-get r :id) requests)))))
        (goblins--note-requests)
        (should (equal (sort approvals #'string<) '("s" "t")))
        (should (equal (sort requests #'string<) '("a" "b")))
        ;; The newest baseline stays.
        (should (equal goblins--seen-approvals '("s" "t")))
        (should (equal goblins--seen-requests '("a" "b")))))))

;;; goblins-goblin-mode

(ert-deftest goblins-goblin-mode-gives-goblin-terminals-their-own-keys ()
  (goblins-test--raid-sidebar
    (let ((terminal (generate-new-buffer " *goblins test terminal*")) shown)
      (unwind-protect
          (with-current-buffer terminal
            (setq-local goblins--session-key (list "/tmp/goblins-test" "daemon-a" "session-c"))
            (goblins-goblin-mode 1)
            (should (eq (key-binding (kbd "C-c g p")) #'goblins-permissions))
            (should (eq (key-binding (kbd "C-c g i")) #'goblins-info))
            (should (eq (key-binding (kbd "C-c g r")) #'goblins-raid))
            (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) source))
                      ((symbol-function 'goblins--display-main) (lambda (b) (setq shown b))))
              (goblins-info)
              (should (equal (buffer-local-value 'goblins--view-session shown) "session-c"))
              (should (derived-mode-p 'goblins-goblin-mode 'fundamental-mode))
              (goblins-permissions)
              (should (eq (buffer-local-value 'major-mode shown) 'goblins-permissions-mode))))
        (kill-buffer terminal)
        (dolist (name (list goblins--info-buffer-name goblins--permissions-buffer-name))
          (when (get-buffer name) (kill-buffer name))))))
  (with-temp-buffer
    (should-error (goblins-info) :type 'user-error)))

;; The sandbox has no display, so the agents' own Ctrl+V cannot reach the
;; clipboard; Emacs writes the image into the goblin and pastes its path.
(ert-deftest goblins-paste-image-writes-into-the-goblin-and-pastes-its-path ()
  (let ((terminal (generate-new-buffer " *goblins test terminal*"))
        (png (unibyte-string #x89 ?P ?N ?G #x0d #x0a #x1a #x0a #x00 #xff))
        directories written pasted redraws)
    (unwind-protect
        (with-current-buffer terminal
          (setq-local goblins--session-key (list "/tmp/goblins-test" "daemon-a" "session-c"))
          (goblins-goblin-mode 1)
          (should (eq (key-binding (kbd "C-c g v")) #'goblins-paste-image))
          (cl-letf (((symbol-function 'goblins--status-buffer) (lambda (&optional _) terminal))
                    ((symbol-function 'goblins--pinned-terminal-host) (lambda () "gribble"))
                    ;; Batch/nox Emacs need not have image decoders. The test
                    ;; passes clipboard bytes through; it never renders them.
                    ((symbol-function 'image-type-available-p) (lambda (type) (eq type 'png)))
                    ((symbol-function 'gui-get-selection)
                     (lambda (_selection type)
                       (pcase type
                         ('TARGETS [TARGETS UTF8_STRING image/png])
                         ('image/png png))))
                    ((symbol-function 'make-directory)
                     (lambda (dir &optional _parents) (push dir directories)))
                    ((symbol-function 'write-region)
                     (lambda (_start _end file &rest _)
                       (push (list file (buffer-string) enable-multibyte-characters
                                   coding-system-for-write)
                             written)))
                    ((symbol-function 'ghostel-paste-string) (lambda (s) (push s pasted)))
                    ((symbol-function 'run-with-timer)
                     (lambda (delay &rest _) (push delay redraws))))
            (goblins-paste-image))
          (should (equal (sort redraws #'<) '(0.2 1)))
          (should (equal directories '("/goblins:gribble:/tmp/goblins-clipboard/")))
          (pcase-let ((`((,file ,bytes ,multibyte ,coding)) written))
            (should (string-match-p "\\`/goblins:gribble:/tmp/goblins-clipboard/[0-9-]+\\.png\\'" file))
            (should (equal bytes png))
            (should-not multibyte)
            (should (eq coding 'no-conversion))
            (should (equal pasted (list (string-remove-prefix "/goblins:gribble:" file))))))
      (kill-buffer terminal)))
  (should (equal (goblins--image-extension 'image/jpeg) "jpg"))
  (should (equal (goblins--image-extension 'image/svg+xml) "svg"))
  (should (equal (goblins--image-extension 'image/webp) "webp"))
  (with-temp-buffer
    (should-error (goblins-paste-image) :type 'user-error)))

;;; Live workspace, from tests/test_emacs.py in a terminal Emacs (emacs -nw)

(defun goblins-test--in-sidebar (&optional text)
  "Select the sidebar window, on the first line matching TEXT if given."
  (select-window (get-buffer-window goblins--sidebar-buffer-name))
  (goto-char (point-min))
  (when text
    (re-search-forward text)
    (beginning-of-line)))

(defun goblins-test--sidebar-text ()
  (with-current-buffer goblins--sidebar-buffer-name
    (substring-no-properties (buffer-string))))

(defun goblins-test--heading-at (dir)
  "The start of the sidebar heading of directory DIR."
  (with-current-buffer goblins--sidebar-buffer-name
    (let ((dir (directory-file-name (expand-file-name dir)))
          (pos (point-min)) found)
      (while (and (not found) pos)
        (when (equal (and (get-text-property pos 'goblins-directory)
                          (expand-file-name (get-text-property pos 'goblins-directory)))
                     dir)
          (setq found pos))
        (setq pos (next-single-property-change pos 'goblins-directory)))
      (or found (error "No heading for %s" dir)))))

(defun goblins-test--heading-text (dir)
  "The text of directory DIR's sidebar heading line."
  (with-current-buffer goblins--sidebar-buffer-name
    (save-excursion
      (goto-char (goblins-test--heading-at dir))
      (buffer-substring-no-properties (point) (line-end-position)))))

(defun goblins-test--group-text (dir)
  "The lines under directory DIR's sidebar heading, up to the next blank line."
  (with-current-buffer goblins--sidebar-buffer-name
    (save-excursion
      (goto-char (goblins-test--heading-at dir))
      (forward-line 1)
      (buffer-substring-no-properties
       (point) (if (re-search-forward "^$" nil t) (point) (point-max))))))

(defun goblins-test--live-session (source name)
  (cl-find name (append (plist-get (buffer-local-value 'goblins--snapshot source) :sessions) nil)
           :key (lambda (s) (plist-get s :agent_name)) :test #'equal))

(defun goblins-test--workspace-scenario ()
  (let* ((goblins-state-directory (getenv "GOBLINS_TEST_STATE"))
         (goblins-executable (or (getenv "GOBLINS_APP") goblins-executable))
         (goblins-reconnect-delays '(0.2))
         (project-one (abbreviate-file-name
                       (file-name-as-directory (getenv "GOBLINS_TEST_PROJECT_ONE"))))
         (ghostel-query-before-killing nil)
         ;; Headings show plain paths: the test projects belong to no project
         ;; (a /tmp under version control would otherwise name them).
         (project-find-functions nil)
         ghostel-used source sidebar page)
    (goblins-workspace)
    (setq sidebar (get-buffer goblins--sidebar-buffer-name)
          source (buffer-local-value 'goblins--sidebar-source sidebar))
    (should (window-parameter (get-buffer-window sidebar) 'window-side))
    ;; The main window shows the status buffer: no goblin terminal yet.
    (should (eq (window-buffer (goblins--main-window)) source))
    (goblins-test--wait (lambda () (string-match-p "› gamma.*\n  \u200b! hello (package)"
                                                   (goblins-test--sidebar-text))))
    ;; Folded goblins are a line each, with their agent's icon (text in a
    ;; terminal) before the name.  Headings are found by their directory:
    ;; a long temporary path is cut to fit the sidebar.
    (should (string-match-p "\\`  › alpha.*\n  › beta"
                            (goblins-test--group-text (getenv "GOBLINS_TEST_PROJECT_ONE"))))
    ;; The directory of the waiting goblin carries its count too.
    (let ((dir (plist-get (goblins-test--live-session source "gamma") :cwd)))
      (should (string-match-p " !1\\'" (goblins-test--heading-text dir)))
      (should (string-match-p "\\`  › delta.*\n  › gamma.*\n  \u200b! hello (package)\n"
                              (goblins-test--group-text dir))))
    ;; Selecting the waiting goblin pops up its request at the bottom.
    (goblins-select-goblin source (plist-get (goblins-test--live-session source "gamma") :id))
    (should (window-parameter (get-buffer-window goblins--popup-buffer-name) 'window-side))
    (should (string-match-p "gamma asks for hello"
                            (with-current-buffer goblins--popup-buffer-name (buffer-string))))
    ;; Attention: the mode line counts the request.
    (goblins-attention-mode 1)
    (should (string-match-p "Goblins!1" goblins--mode-line-string))
    ;; n finds the waiting goblin, p shows its request focused, d denies it.
    (goblins-test--in-sidebar)
    (goblins-sidebar-next-pending)
    (should (looking-at-p "  › gamma"))
    (goblins-sidebar-permissions)
    ;; Views open right of the status buffer, which holds the agent's place.
    (should (eq (window-buffer (goblins--main-window)) source))
    (with-current-buffer (window-buffer (goblins--right-window))
      (should (eq major-mode 'goblins-permissions-mode))
      (should (equal (plist-get (oref (magit-current-section) record) :package) "hello"))
      (goblins-permissions-deny)
      (goblins-test--wait (lambda () (string-match-p "History (1)" (buffer-string))))
      (should (string-match-p "hello  denied" (buffer-string))))
    (goblins-test--wait (lambda () (equal goblins--mode-line-string "")))
    ;; Decided: the popup is gone.
    (should-not (get-buffer-window goblins--popup-buffer-name))
    ;; I shows the goblin's info.
    (goblins-test--in-sidebar "^  › alpha")
    (goblins-sidebar-info)
    (with-current-buffer (window-buffer (goblins--right-window))
      (should (string-match-p (concat "Directory +" (regexp-quote (directory-file-name project-one)))
                              (buffer-string))))
    ;; q in a view puts back what its window showed before: the
    ;; permissions view, then (that window was opened for it) nothing.
    (select-window (goblins--right-window))
    (call-interactively (key-binding "q"))
    (should (equal (mapcar #'window-buffer (goblins--main-windows))
                   (list source (get-buffer goblins--permissions-buffer-name))))
    (select-window (goblins--right-window))
    (call-interactively (key-binding "q"))
    (should (equal (mapcar #'window-buffer (goblins--main-windows)) (list source)))
    ;; r creates a raid around alpha and opens its page.
    (goblins-test--in-sidebar "^  › alpha")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "crew")))
      (goblins-raid))
    (setq page (get-buffer goblins--raid-buffer-name))
    (should (eq (window-buffer (goblins--right-window)) page))
    (with-current-buffer page
      (goblins-test--wait (lambda () (string-match-p "Members (1)\n  ● alpha (shell)  owner"
                                                     (buffer-string))))
      ;; i invites the candidate at point; R sets its role; x kicks it.
      (goto-char (point-min))
      (re-search-forward "Available")
      (re-search-forward "● beta")
      (goblins-raid-invite)
      (goblins-test--wait (lambda () (string-match-p "Members (2)" (buffer-string))))
      (goto-char (point-min))
      (re-search-forward "● beta")
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "reviewer")))
        (goblins-raid-set-role))
      (goblins-test--wait (lambda () (string-match-p "beta (shell)  reviewer" (buffer-string))))
      (goto-char (point-min))
      (re-search-forward "● beta")
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
        (goblins-raid-kick))
      (goblins-test--wait (lambda () (string-match-p "Members (1)" (buffer-string)))))
    ;; i in the sidebar invites beta again, choosing the raid.
    (goblins-test--wait (lambda () (string-match-p "⚔ crew" (goblins-test--sidebar-text))))
    (goblins-test--in-sidebar "^  › beta")
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "crew")))
      (goblins-sidebar-invite))
    (goblins-test--wait
     (lambda () (equal (plist-get (plist-get (goblins-test--live-session source "beta") :raid) :name)
                       "crew")))
    ;; K stops delta, which then leaves the sidebar.
    (goblins-test--in-sidebar "^  › delta")
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
      (goblins-sidebar-stop))
    (goblins-test--wait (lambda () (not (string-match-p "delta" (goblins-test--sidebar-text)))))
    ;; D on the raid heading dissolves the raid; the page says so.
    (goblins-test--in-sidebar "⚔ crew")
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
      (goblins-sidebar-destroy-raid))
    (goblins-test--wait (lambda () (not (string-match-p "⚔ crew" (goblins-test--sidebar-text)))))
    (with-current-buffer page
      (should (string-match-p "no longer exists" (buffer-string))))
    ;; A lost stream reconnects by itself.
    (with-current-buffer source (goblins--fail "Simulated loss"))
    (should (string-match-p "reconnecting" (buffer-local-value 'goblins--notice source)))
    (goblins-test--wait (lambda () (equal (buffer-local-value 'goblins--notice source) "Connected")))
    (goblins-test--wait (lambda () (string-match-p "alpha" (goblins-test--sidebar-text))))
    ;; Switching attaches a terminal in goblins-goblin-mode, shown in the main
    ;; window.
    (when (and (require 'ghostel nil t) (require 'ghostel-module nil t))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "alpha")))
        (let ((goblins-switch-use-consult nil)) (goblins-switch)))
      (let ((terminal (window-buffer (goblins--main-window))))
        ;; The agent replaces the status buffer, alone beside the sidebar.
        (should (equal (mapcar #'window-buffer (goblins--main-windows)) (list terminal)))
        (with-current-buffer terminal
          (should (derived-mode-p 'ghostel-mode))
          (should goblins-goblin-mode)
          (should (eq (key-binding (kbd "C-c g p")) #'goblins-permissions)))
        (goblins-test--in-sidebar "^  › alpha")
        (should (overlays-at (point)))
        (kill-buffer terminal)
        (setq ghostel-used t)))
    ;; A customized workspace: each goblin's info at the right edge, no sidebar.
    (let ((goblins-workspace-buffer-alist
           '((agent . goblins-workspace-agent-buffer) (info . goblins-info-buffer)))
          (goblins-workspace-display-buffer-alist
           (cons '((category . info) (display-buffer-in-side-window)
                   (side . right) (window-width . 40))
                 goblins-workspace-display-buffer-alist))
          (info (lambda ()
                  (let ((window (get-buffer-window goblins--info-buffer-name)))
                    (should (eq (window-parameter window 'window-side) 'right))
                    (should (= (window-total-width window) 40))
                    (with-current-buffer (window-buffer window) (buffer-string))))))
      (goblins-workspace-refresh)
      (should-not (get-buffer-window goblins--sidebar-buffer-name))
      (goblins-select-goblin source (plist-get (goblins-test--live-session source "beta") :id))
      (should (string-match-p "beta" (funcall info)))
      (goblins-select-goblin source (plist-get (goblins-test--live-session source "gamma") :id))
      (should (string-match-p "gamma" (funcall info)))
      (should-not (goblins-test--window-side goblins--sidebar-buffer-name)))
    ;; The options as they were: refreshing brings the sidebar back.
    (goblins-workspace-refresh)
    (should-not (get-buffer-window goblins--info-buffer-name))
    (goblins-attention-mode -1)
    ;; q leaves the workspace.
    (goblins-test--in-sidebar)
    (goblins-workspace-quit)
    (should-not (get-buffer goblins--sidebar-buffer-name))
    (if ghostel-used "ok ghostel" "ok")))

(defun goblins-test-workspace-live ()
  "Run the workspace scenario, write ok or the failure to the result file, exit."
  (let ((result (getenv "GOBLINS_TEST_RESULT")))
    (condition-case err
        (let ((outcome (goblins-test--workspace-scenario)))
          (when (equal outcome "ok ghostel")
            (ert-info ("launch in Ghostel after leaving the workspace")
              (goblins-test-run-live)))
          (write-region outcome nil result))
      (error (write-region (format "%S\n%s" err (goblins-test--sidebar-text-safe))
                           nil result)))
    (kill-emacs 0)))

(defun goblins-test--sidebar-text-safe ()
  (if (get-buffer goblins--sidebar-buffer-name) (goblins-test--sidebar-text) "(no sidebar)"))

;;; Review fixes

(ert-deftest goblins-workspace-is-a-command-after-requiring-goblins ()
  "The documented setup only requires `goblins'; the workspace must still load."
  (with-temp-buffer
    (let ((code (call-process
                 (expand-file-name invocation-name invocation-directory) nil t nil
                 "--batch" "-Q" (concat "--init-directory=" user-emacs-directory) "-l"
                 (expand-file-name "../tests/emacs-init.el"
                                   (file-name-directory (file-truename (locate-library "goblins"))))
                 "-L" (file-name-directory (locate-library "goblins"))
                 "--eval" "(require 'goblins)"
                 "--eval" (concat "(kill-emacs (if (and (commandp 'goblins-workspace)"
                                  " (not (featurep 'goblins-workspace))) 0 1))"))))
      (should (eq code 0)))))

(ert-deftest goblins-editor-approval-applies-before-tramp-loads ()
  "The first edit in a fresh Emacs waits too: visiting it is what loads TRAMP."
  (with-temp-buffer
    (let ((code (call-process
                 (expand-file-name invocation-name invocation-directory) nil t nil
                 "--batch" "-Q" (concat "--init-directory=" user-emacs-directory) "-l"
                 (expand-file-name "../tests/emacs-init.el"
                                   (file-name-directory (file-truename (locate-library "goblins"))))
                 "-L" (file-name-directory (locate-library "goblins"))
                 "--eval" "(progn (require 'goblins) (require 'server))"
                 "--eval" (concat "(let ((client (start-process \"client\" nil \"sleep\" \"10\")))"
                                  " (server-execute client '((\"/goblins:g:/x\")) nil nil nil nil nil nil)"
                                  " (kill-emacs (if (and goblins--pending-edits"
                                  " (not (get-file-buffer \"/goblins:g:/x\"))) 0 1)))"))))
      (should (eq code 0)))))

(ert-deftest goblins-sidebar-moves-to-waiting-goblins-also-in-folded-groups ()
  "Two visible waiting goblins must not hide a third one in a folded group."
  (pcase-dolist (`(,command ,folded ,start . ,expected)
                 '((goblins-sidebar-next-pending
                    "/p/two/" nil "session-a" "session-b" "session-e" "session-a")
                   (goblins-sidebar-previous-pending
                    "/p/two/" nil "session-e" "session-b" "session-a" "session-e")
                   ;; Past the end, into a folded raid.
                   (goblins-sidebar-next-pending
                    "⚔ zeta" "session-e" "session-a" "session-b")))
    (goblins-test--sidebar goblins-test--raid-sessions
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :permissions
                         (vector (goblins-test--request-in "x" "session-a" "pending")
                                 (goblins-test--request-in "y" "session-b" "pending")
                                 (goblins-test--request-in "z" "session-e" "pending")))))
      (goblins--sidebar-render)
      (should (eq (key-binding (kbd "N")) #'goblins-sidebar-previous-pending))
      ;; Fold raid alpha (nobody waiting) and a group with a waiting goblin.
      (goto-char (point-min))
      (goblins-sidebar-fold)
      (goto-char (point-min))
      (re-search-forward (concat "^▾ " folded))
      (goblins-sidebar-fold)
      (should (string-match-p (concat "▸ " folded) (buffer-string)))
      (goto-char (point-min))
      (when start (re-search-forward start))
      (let (visited)
        (dolist (_ expected)
          (funcall command)
          (push (get-text-property (point) 'goblins-id) visited))
        (should (equal (nreverse visited) expected)))
      ;; Only the group of the goblin moved to was unfolded.
      (should (string-match-p "▸ ⚔ alpha" (buffer-string)))
      (should (string-match-p (concat "▾ " folded) (buffer-string)))
      ;; With nobody else waiting, it stays put.
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :permissions
                         (vector (goblins-test--request-in "x" "session-a" "pending")))))
      (goblins--sidebar-render)
      (goto-char (point-min))
      (re-search-forward "session-a")
      (beginning-of-line)
      (let ((here (point)))
        (funcall command)
        (should (= (point) here))))))

(ert-deftest goblins-permissions-view-remembers-each-pending-request-once ()
  (goblins-test--view (list (goblins-test--request-in "r1" "session-a" "pending")
                            (goblins-test--request-in "r2" "session-a" "ready"))
    (with-current-buffer (goblins--permissions-buffer source "session-a")
      (dotimes (_ 50) (goblins--permissions-render))
      (should (equal goblins--permissions-seen '("r1")))
      ;; Settled requests are forgotten.
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :permissions
                         (vector (goblins-test--request-in "r1" "session-a" "denied")))))
      (goblins--permissions-render)
      (should-not goblins--permissions-seen))))


;;; TRAMP

(require 'goblins-tramp)
(defvar goblins-test--pwned nil)

(ert-deftest goblins-tramp-hosts-and-osc7-directories ()
  (should (equal (goblins--osc7-directory "file://sandbox/tmp/a%20b" "gribble")
                 "/goblins:gribble:/tmp/a b/"))
  (should (equal (goblins--osc7-directory "kitty-shell-cwd://sandbox/w" "a.b")
                 "/goblins:a.b:/w/"))
  (should-not (goblins--osc7-directory "file://sandbox/x%0Ay" "gribble"))
  (should-not (goblins--osc7-directory "/plain" "gribble")))

(ert-deftest goblins-terminals-track-directories-as-goblins-paths ()
  (with-temp-buffer
    (setq-local ghostel-identity '((kind . goblins-shell) (host . "snaga")
                                   (session . "i-s3") (instance . "i")))
    (setq-local goblins--directory "/state")
    (let ((goblins--pins (make-hash-table :test #'equal))
          (called nil))
      (goblins--ghostel-directory (lambda (_) (setq called t)) "file://sandbox/tmp/x")
      (should-not called)
      (should (equal default-directory "/goblins:snaga:/tmp/x/"))
      ;; Pinned from the terminal's identity, before any TRAMP use.
      (should (equal (goblins-pin "snaga") '("/state" "i" "i-s3")))
      ;; A host pinned to another goblin falls back to the session ID.
      (puthash "snaga" '("/state" "i" "i-s1") goblins--pins)
      (goblins--ghostel-directory #'ignore "file://sandbox/w")
      (should (equal default-directory "/goblins:i-s3:/w/")))
    (setq-local ghostel-identity '((kind . exec)))
    (let ((called nil))
      (goblins--ghostel-directory (lambda (dir) (setq called dir)) "file://host/tmp/y")
      (should (equal called "file://host/tmp/y")))))

(ert-deftest goblins-agent-terminals-stay-in-their-project ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one" :agent_name "gribble")
                               (goblins-test--session "session-b" :agent_name "snaga"))
    ;; A sandbox's report never reaches Ghostel's own tracking.
    (let* ((goblins--pins (make-hash-table :test #'equal))
           called (report (lambda (dir) (setq called dir))))
      (with-temp-buffer
        (setq-local goblins--directory "/tmp/goblins-test")
        ;; The agent's reports don't move it: it stays in the project.
        (setq-local ghostel-identity '((kind . goblins) (session . "session-a")
                                       (instance . "daemon-a") (host . "gribble")))
        (goblins--ghostel-directory report "file://sandbox/tmp/x")
        (should (equal default-directory "/p/one/"))
        ;; Without a project, its own /workspace, inside the goblin.
        (setq-local ghostel-identity '((kind . goblins) (session . "session-b")
                                       (instance . "daemon-a") (host . "snaga")))
        (goblins--ghostel-directory report "file://sandbox/tmp/x")
        (should (equal default-directory "/goblins:snaga:/workspace/"))
        (should (equal (goblins-pin "snaga") '("/tmp/goblins-test" "daemon-a" "session-b")))
        (should-not called)))))

;; A goblin that works in a worktree: its terminal, the sidebar and the launch command.
(ert-deftest goblins-agent-terminals-follow-their-worktree ()
  (let ((worktree '(:label "fix" :path "/w/api/fix")))
    (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/api" :selected_directory worktree)
                                 (goblins-test--session "session-b" :cwd "/p/api")
                                 (goblins-test--session "session-c" :cwd "/p/api"
                                                        :selected_directory '(:label "x" :path "/w/api/x")
                                                        :state "stopped"))
      (should (equal (goblins--session-directory (goblins-test--session "s" :cwd "/p/api" :selected_directory worktree))
                     "/w/api/fix"))
      (should (equal (goblins--session-directory (goblins-test--session "s" :cwd "/p/api"))
                     "/p/api"))
      (let ((main '(:cwd "/w/api/fix" :selected_directory (:path "/p/api" :label nil))))
        (should (equal (goblins--session-directory main) "/p/api"))
        (should-not (goblins--session-worktree main)))
      ;; Clearing a selection restores the pinned launch directory.
      (should (equal (goblins--session-directory
                      (goblins-test--session "s" :cwd "/w/api/fix" :selected_directory nil))
                     "/w/api/fix"))
      (should-not (goblins--session-directory (goblins-test--session "s")))
      (let* ((terminal (lambda (session)
                         (with-current-buffer (generate-new-buffer " *goblins test terminal*")
                           (setq-local goblins--directory "/tmp/goblins-test"
                                       ghostel-identity `((kind . goblins) (session . ,session)
                                                          (instance . "daemon-a"))
                                       default-directory "/p/api/")
                           (current-buffer))))
             (a (funcall terminal "session-a"))
             (b (funcall terminal "session-b"))
             (c (funcall terminal "session-c")))
        (unwind-protect
            (progn
              ;; The snapshot moves a running terminal into its goblin's worktree.
              (with-current-buffer source (goblins--follow-worktrees))
              (should (equal (buffer-local-value 'default-directory a) "/w/api/fix/"))
              (should (equal (buffer-local-value 'default-directory b) "/p/api/"))
              (should (equal (buffer-local-value 'default-directory c) "/p/api/"))
              ;; Cleared again, it is back in the working directory.
              (with-current-buffer source
                (setq goblins--snapshot
                      (list :instance "daemon-a"
                            :sessions (vector (goblins-test--session "session-a" :cwd "/p/api")))))
              (with-current-buffer source (goblins--follow-worktrees))
              (should (equal (buffer-local-value 'default-directory a) "/p/api/"))
              ;; One launched in its worktree goes back to the main checkout.
              (with-current-buffer a (setq default-directory "/w/api/fix/"))
              (with-current-buffer source
                (setq goblins--snapshot
                      (list :instance "daemon-a"
                            :sessions (vector (goblins-test--session "session-a" :cwd "/w/api/fix"
                                                                     :selected_directory '(:path "/p/api" :label nil))))))
              (with-current-buffer source (goblins--follow-worktrees))
              (should (equal (buffer-local-value 'default-directory a) "/p/api/"))
              ;; Directory reports from the agent still do not move it.
              (with-current-buffer a
                (goblins--ghostel-directory #'ignore "file://sandbox/tmp/x")
                (should (equal default-directory "/p/api/"))))
          (mapc #'kill-buffer (list a b c)))))))

;; A raid of goblins in a worktree named after it: its merged heading is too
;; wide for the sidebar.
(defconst goblins-test--worktree-raid
  (let ((worktree '(:label "sidebar-mouse" :path "/w/goblins/sidebar-mouse")))
    (list (goblins-test--session "nugget" :cwd "/p/goblins" :selected_directory worktree
                                 :agent_state "idle" :raid '(:id "r1" :name "sidebar-mouse"))
          (goblins-test--session "sidebar-review" :cwd "/p/goblins" :selected_directory worktree
                                 :agent_state "idle"
                                 :raid '(:id "r1" :name "sidebar-mouse" :role "reviewer")))))

(ert-deftest goblins-sidebar-wraps-a-merged-heading-that-does-not-fit ()
  (goblins-test--sidebar goblins-test--worktree-raid
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⚔ sidebar-mouse\n    goblins ⎇ sidebar-mouse\n"
                           (goblins-test--row "  › nugget" "○")
                           (goblins-test--row "  › sidebar-review (reviewer)" "○"))))
    ;; The second line is part of the heading: one step, one selection, and
    ;; it acts on the raid.
    (goto-char (point-min))
    (goblins-sidebar-next)
    (should (equal (get-text-property (point) 'goblins-id) "nugget"))
    (goblins-sidebar-previous)
    (should (bobp))
    (forward-line 1)
    (should (equal (goblins--sidebar-selection) (cons (point-min) (line-beginning-position 2))))
    ;; Its indentation is not masked: the highlight is one rectangle.
    (should-not (cl-some (lambda (o) (overlay-get o 'goblins-margin))
                         (overlays-in (point) (line-end-position))))
    (should (equal (get-text-property (point) 'goblins-raid) "sidebar-mouse"))
    (goblins-sidebar-fold)
    (should (equal (goblins-test--sidebar-plain)
                   "▸ ⚔ sidebar-mouse\n    goblins ⎇ sidebar-mouse\n"))
    ;; Where it fits it stays on one line.
    (let ((goblins-sidebar-width 60))
      (goblins-sidebar-fold)
      (should (string-prefix-p "▾ ⚔ sidebar-mouse · goblins ⎇ sidebar-mouse\n  › nugget"
                               (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-aligns-a-headings-second-line-by-pixels ()
  ;; In a GUI the fold arrow and the icon may be wider than their columns:
  ;; the second line's blank is as wide as they show.
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'string-pixel-width)
             (lambda (text &rest _) (* 7 (length text)))))
    (should (equal (get-text-property 0 'display (goblins--sidebar-blank "▾ ⚔ "))
                   '(space :width (28)))))
  (should (equal (get-text-property 0 'display (goblins--sidebar-blank "▾ "))
                 '(space :width 2))))

(ert-deftest goblins-sidebar-cuts-the-role-then-the-name-to-keep-the-badges ()
  (let ((goblins-sidebar-width 28))
    (goblins-test--sidebar goblins-test--worktree-raid
      ;; The icon may take two columns, where Emacs draws it as an image.
      (should (string-suffix-p "  › sidebar-review (re…)  ○\n" (goblins-test--sidebar-plain))))
    (goblins-test--sidebar
        (list (goblins-test--session "a-very-long-goblin-name" :cwd "/p" :agent_state "idle"
                                     :raid '(:id "r1" :name "zeta" :role "reviewer")))
      (should (string-suffix-p "  › a-very-long-goblin-…  ○\n" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-can-be-resized ()
  (let ((goblins--sidebar-resized-width nil))
    (goblins-test--sidebar goblins-test--worktree-raid
      (rename-buffer goblins--sidebar-buffer-name)
      (save-window-excursion
        (delete-other-windows)
        (let ((window (goblins--sidebar-show source)))
          (should (eql (window-total-width window) goblins-sidebar-width))
          (should-not window-size-fixed)
          ;; Dragging its edge resizes it; its text fits the new width.
          (adjust-window-trailing-edge window 26 t)
          (goblins--sidebar-resized window)
          (should (eql goblins--sidebar-resized-width 60))
          (should (string-prefix-p "▾ ⚔ sidebar-mouse · goblins ⎇ sidebar-mouse\n"
                                   (buffer-substring-no-properties (point-min) (point-max))))
          ;; Other windows splitting and balancing leave it alone.
          (balance-windows)
          (should (eql (window-total-width window) 60))
          ;; Remembered even when a redraw came first and already fits it.
          (adjust-window-trailing-edge window -6 t)
          (goblins--sidebar-render)
          (goblins--sidebar-resized window)
          (should (eql goblins--sidebar-resized-width 54))
          (should (eql (window-preserved-size window t) (window-body-width window t)))
          (adjust-window-trailing-edge window 6 t)
          (goblins--sidebar-resized window)
          ;; The next sidebar opens at that width.
          (delete-window window)
          (should (eql (window-total-width (goblins--sidebar-show source)) 60)))))))

(ert-deftest goblins-sidebar-groups-by-worktree ()
  (let ((fix '(:label "fix-login" :path "/w/api/fix-login"))
        (goblins-sidebar-width 80))
    (goblins-test--sidebar
        (list (goblins-test--session "session-a" :cwd "/p/api")
              (goblins-test--session "session-b" :cwd "/p/api" :selected_directory fix)
              (goblins-test--session "session-c" :cwd "/p/api" :selected_directory fix))
      (let ((text (goblins-test--sidebar-plain)))
        ;; The worktree is its own group, named by its repository's folder and itself.
        (should (string-match-p "^▾ api ⎇ fix-login (/w/api/fix-login)$" text))
        (should (string-match-p "^▾ /p/api/ !1$" text))
        (should (string-match-p "^▾ api ⎇ fix-login.*\n  › session-b\n  › session-c" text))
        (should (equal (goblins--sidebar-group-keys (goblins-test--session "s" :cwd "/p/api" :selected_directory fix))
                       '((dir nil "/w/api/fix-login")))))
      (goto-char (point-min))
      (search-forward "▾ api ⎇ fix-login")
      (should (eq (get-text-property (1- (point)) 'face) 'goblins-sidebar-project))
      ;; Starting another goblin from the heading starts it in the worktree.
      (should (equal (goblins--sidebar-directory-at-point) "/w/api/fix-login"))
      (should (equal (substring-no-properties (goblins--sidebar-directory-label "/w/api/fix-login" nil '("api" . "fix-login")))
                     "api ⎇ fix-login")))))

(ert-deftest goblins-run-with-worktree-makes-the-worktree-and-runs-a-goblin ()
  (let* ((root (file-name-as-directory (make-temp-file "goblins-worktrees" t)))
         (status (generate-new-buffer " *goblins test status*"))
         (terminal (generate-new-buffer " *goblins test terminal*"))
         (default-directory (file-name-as-directory (make-temp-file "goblins-repo" t)))
         git calls launched (branch-exists nil) (common "/code/api/.git")
         (directory root))
    (with-current-buffer terminal
      (setq-local goblins--session-key '("/tmp/goblins-test" "daemon-a" "session-w")))
    (unwind-protect
        (cl-letf (((symbol-function 'goblins--connect) (lambda (&optional _) status))
                  ((symbol-function 'goblins--host-call)
                   (lambda (_source method params)
                     (push (cons method params) calls)
                     (when (eq method 'server.status) (list :worktrees_directory directory))))
                  ((symbol-function 'goblins-run)
                   (lambda (directory &optional _display _ask) (push directory launched) terminal))
                  ((symbol-function 'process-file)
                   (lambda (_program _in _out _display &rest arguments)
                     (push arguments git)
                     (cond ((equal (car arguments) "rev-parse")
                            (insert common "\n") 0)
                           ((equal (car arguments) "show-ref") (if branch-exists 0 1))
                           (t 0)))))
          ;; A new branch: one Git call to make the worktree, then the goblin, then the prompt.
          (should (eq (goblins-run-with-worktree "fix" :prompt "Fix the login.") terminal))
          (let ((path (expand-file-name "fix" (expand-file-name "api" root))))
            (should (equal launched (list path)))
            (should (member (list "worktree" "add" "-b" "fix" path) git))
            (should (equal (cdr (assq 'messages.send calls))
                           (list :key (plist-get (cdr (assq 'messages.send calls)) :key)
                                 :to "session-w" :body "Fix the login."))))
          ;; An existing branch is checked out; an existing worktree is reused; no prompt, no message.
          (setq git nil calls nil launched nil branch-exists t)
          (goblins-run-with-worktree "old")
          (should (member (list "worktree" "add" (expand-file-name "old" (expand-file-name "api" root)) "old")
                          git))
          (should-not (assq 'messages.send calls))
          (setq git nil launched nil)
          (make-directory (expand-file-name "old" (expand-file-name "api" root)) t)
          (goblins-run-with-worktree "old")
          (should-not (cl-find "add" git :key #'cadr :test #'equal))
          (should (equal launched (list (expand-file-name "old" (expand-file-name "api" root)))))
          ;; Bad names, no repository and worktrees off are refused before anything runs.
          (setq launched nil)
          (dolist (bad '("a/b" ".git" "-x" ""))
            (should-error (goblins-run-with-worktree bad) :type 'user-error))
          (setq common "/code/api")
          (should-error (goblins-run-with-worktree "ok") :type 'user-error)
          (setq common "/code/api/.git")
          (setq directory nil)
          (should-error (goblins-run-with-worktree "ok") :type 'user-error)
          (should-not launched))
      (mapc #'kill-buffer (list status terminal))
      (delete-directory default-directory t)
      (delete-directory root t))))

(ert-deftest goblins-a-worktree-for-a-remote-daemon-is-made-on-its-machine ()
  (let ((goblins-endpoints '(("box" :host "buildbox" :state-dir "/run/goblins")))
        (status (generate-new-buffer " *goblins test status*"))
        git made launched)
    (with-current-buffer status (setq goblins--directory "/ssh:buildbox:/run/goblins"))
    (unwind-protect
        (cl-letf (((symbol-function 'goblins--connect) (lambda (&optional _) status))
                  ((symbol-function 'goblins--host-call)
                   (lambda (&rest _) (list :worktrees_directory "/w")))
                  ((symbol-function 'goblins-run)
                   (lambda (directory &optional _display _ask) (push directory launched) nil))
                  ((symbol-function 'file-directory-p) (lambda (_) nil))
                  ((symbol-function 'make-directory) (lambda (dir &rest _) (push dir made)))
                  ((symbol-function 'process-file)
                   (lambda (_program _in _out _display &rest arguments)
                     (push (cons default-directory arguments) git)
                     (cond ((equal (car arguments) "rev-parse") (insert "/code/api/.git\n") 0)
                           ((equal (car arguments) "show-ref") 1)
                           (t 0)))))
          ;; Git runs where the repository is and gets the path as it is
          ;; there; Emacs's own file operations get the remote name.
          (let ((default-directory "/ssh:buildbox:/code/api/"))
            (goblins-run-with-worktree "fix"))
          (should (equal made '("/ssh:buildbox:/w/api/")))
          (should (equal (car git) '("/ssh:buildbox:/code/api/"
                                     "worktree" "add" "-b" "fix" "/w/api/fix")))
          (should (equal launched '("/ssh:buildbox:/w/api/fix")))
          ;; A repository here cannot get a worktree on that machine.
          (setq git nil)
          (with-temp-buffer
            (setq goblins--directory "/ssh:buildbox:/run/goblins"
                  default-directory "/code/api/")
            (should-error (goblins-run-with-worktree "fix") :type 'user-error))
          (should-not git))
      (kill-buffer status))))

(ert-deftest goblins-run-with-worktree-completes-the-repository-worktrees ()
  (let* ((root (file-name-as-directory (make-temp-file "goblins-worktrees" t)))
         (folder (expand-file-name "api" root))
         (status (generate-new-buffer " *goblins test status*"))
         asked)
    ;; Worktrees have a .git file; other directories and files are not offered.
    (dolist (name '("fix-login" "b-feature"))
      (make-directory (expand-file-name name folder) t)
      (write-region "gitdir: /code/api/.git/worktrees/x\n" nil
                    (expand-file-name ".git" (expand-file-name name folder))))
    (make-directory (expand-file-name "plain" folder) t)
    (write-region "" nil (expand-file-name "notes" folder))
    (unwind-protect
        (cl-letf (((symbol-function 'goblins--connect) (lambda (&optional _) status))
                  ((symbol-function 'goblins--host-call)
                   (lambda (_source method _params)
                     (when (eq method 'server.status) (list :worktrees_directory root))))
                  ((symbol-function 'process-file)
                   (lambda (_program _in _out _display &rest _arguments)
                     (insert "/code/api/.git\n") 0))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt collection &optional _pred require-match &rest _)
                     (setq asked (list collection require-match))
                     "new-one")))
          (should (equal (goblins--read-worktree-name) "new-one"))
          ;; Sorted, and a new name is allowed.
          (should (equal asked '(("b-feature" "fix-login") nil)))
          ;; No folder yet: nothing to offer, but a name can still be typed.
          (delete-directory folder t)
          (goblins--read-worktree-name)
          (should (equal asked '(nil nil))))
      (kill-buffer status)
      (delete-directory root t))))

(ert-deftest goblins-find-file-visits-any-path-inside-the-goblin ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one" :agent_name "gribble"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (file (generate-new-buffer " *goblin file*"))
          read shown)
      (unwind-protect
          (cl-letf (((symbol-function 'read-file-name)
                     (lambda (&rest _) (setq read default-directory) "/goblins:gribble:/etc/hosts"))
                    ((symbol-function 'find-file-noselect)
                     (lambda (name &rest _) (should (equal name "/goblins:gribble:/etc/hosts")) file))
                    ((symbol-function 'goblins-select-goblin)
                     (lambda (src id right &rest _) (setq shown (list src id right)))))
            (goblins-find-file (goblins--snapshot-session
                                (buffer-local-value 'goblins--snapshot source) "session-a")
                               source)
            ;; Reading starts in its working directory, inside the goblin.
            (should (equal read "/goblins:gribble:/p/one/"))
            (should (equal shown (list source "session-a" file))))
        (kill-buffer file))
      (should (eq (key-binding "f") #'goblins-sidebar-find-file)))
    (with-temp-buffer
      (goblins-goblin-mode 1)
      (should (eq (key-binding (kbd "C-c g f")) #'goblins-find-file)))))

(ert-deftest goblins-tramp-resolves-names-like-the-daemon ()
  (let ((sessions (list (list :id "s1" :agent_name "gribble" :state "stopped")
                        (list :id "s2" :agent_name "gribble" :state "running")
                        (list :id "s3" :agent_name "snaga" :state "running")
                        (list :id "s4" :agent_name "snaga" :state "running"))))
    ;; A running goblin by name, any goblin by session ID.
    (should (equal (plist-get (goblins-tramp--match "gribble" sessions) :id) "s2"))
    (should (equal (plist-get (goblins-tramp--match "s1" sessions) :id) "s1"))
    (should-not (goblins-tramp--match "gribble.snaga" sessions))
    ;; The daemon keeps live names unique; should two run, neither is chosen.
    (should-error (goblins-tramp--match "snaga" sessions))
    (should-not (goblins-tramp--match "nobody" sessions))))

(ert-deftest goblins-tramp-files-get-only-safe-local-variables ()
  "The policy applies when local variables are processed, before any hook."
  (setq goblins-test--pwned nil)
  (dolist (name '("/goblins:gribble:/tmp/f.txt" "/tmp/goblins-local.txt"))
    (with-temp-buffer
      (insert "-*- eval: (setq goblins-test--pwned t); fill-column: 33; "
              "goblins-test--unsafe: 7 -*-\n")
      (setq buffer-file-name name)
      (let ((enable-local-variables t)
            (enable-local-eval t)
            (remote (goblins-tramp-file-p name)))
        (cl-letf (((symbol-function 'hack-local-variables-confirm) (lambda (&rest _) t)))
          (hack-local-variables))
        (should (= fill-column 33))
        (should (eq (local-variable-p 'goblins-test--unsafe) (not remote)))
        (should (eq goblins-test--pwned (not remote))))
      (setq buffer-file-name nil)))
  (setq goblins-test--pwned nil))

(ert-deftest goblins-tramp-buffers-are-never-saved-in-desktops ()
  (require 'desktop)
  (should-not (desktop-save-buffer-p "/goblins:gribble:/tmp/f" "f" 'text-mode))
  (should (desktop-save-buffer-p "/tmp/f" "f" 'text-mode))
  ;; Dired and vc-dir buffers visit no file: their directory decides.
  (with-current-buffer (get-buffer-create "goblins-test-dired")
    (unwind-protect
        (progn
          (setq default-directory "/goblins:gribble:/tmp/")
          (should-not (desktop-save-buffer-p nil (buffer-name) 'dired-mode))
          (setq default-directory "/tmp/")
          (should (desktop-save-buffer-p nil (buffer-name) 'dired-mode)))
      (kill-buffer))))

;;; Shells, Eshell and Dired

(defvar ghostel--process)

(defun goblins-test--shell (id number &optional process)
  "A buffer like goblin ID's open shell NUMBER of the test daemon, running PROCESS."
  (let ((buffer (generate-new-buffer " *goblins test shell*")))
    (with-current-buffer buffer
      (setq-local ghostel-identity `((kind . goblins-shell) (session . ,id)
                                     (instance . "daemon-a")))
      (setq-local ghostel--process process)
      (setq-local goblins--directory "/tmp/goblins-test")
      (setq-local goblins--shell-number number)
      (add-hook 'kill-buffer-hook #'goblins-tramp--shell-closed nil t))
    buffer))

(ert-deftest goblins-sidebar-lists-shells-below-their-goblin ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p" :execs 1)
                               (goblins-test--session "session-b" :cwd "/p"))
    (let* ((process (start-process "goblins-test-shell" nil "sleep" "60"))
           (first (goblins-test--shell "session-a" 1 process))
           (second (goblins-test--shell "session-a" 2))
           (elsewhere (goblins-test--shell "session-a" 3 process))
           shown)
      (unwind-protect
          (progn
            ;; Another daemon's shell with the same session ID is not listed.
            (with-current-buffer elsewhere (setq goblins--directory "/elsewhere"))
            (setq goblins--sidebar-view 'all)
            (goblins--sidebar-render-all)
            (should (equal (goblins-test--sidebar-plain)
                           (concat "▾ /p/ !1\n  › session-a\n    shell\n    ! hello (package)\n"
                                   "    ⇄ Tramp connected\n  › shell\n  › shell 2 · exited\n"
                                   "  › session-b\n    shell\n")))
            (should (eq (goblins-tramp--shell-number "/tmp/goblins-test" "session-a") 3))
            ;; Movement stops on shells; the goblin's commands apply there too.
            (goto-char (point-min))
            (goblins-sidebar-next 2)
            (should (eq (get-text-property (point) 'goblins-terminal) first))
            (should (equal (goblins--sidebar-goblin-at-point) (cons source "session-a")))
            (should (equal (goblins--sidebar-directory-at-point) "/p"))
            (cl-letf (((symbol-function 'goblins-select-goblin)
                       (lambda (src id right &rest _) (setq shown (list src id right)))))
              (goblins-sidebar-dwim))
            (should (equal shown (list source "session-a" first)))
            ;; Point stays on its shell; a killed shell leaves the sidebar.
            (goblins--sidebar-render)
            (should (eq (get-text-property (point) 'goblins-terminal) first))
            (kill-buffer second)
            (should-not (string-match-p "shell 2" (buffer-string)))
            (should (eq (goblins-tramp--shell-number "/tmp/goblins-test" "session-a") 2)))
        (delete-process process)
        (mapc #'kill-buffer (seq-filter #'buffer-live-p (list first second elsewhere)))))))

(ert-deftest goblins-t-e-and-d-open-a-terminal-eshell-and-dired ()
  (with-temp-buffer
    (goblins-sidebar-mode)
    (dolist (binding '(("t" . goblins-sidebar-terminal) ("e" . goblins-sidebar-eshell)
                       ("d" . goblins-sidebar-dired)))
      (should (eq (key-binding (kbd (car binding))) (cdr binding))))
    (should (memq (key-binding (kbd "S")) '(nil undefined))))
  (with-temp-buffer
    (goblins-goblin-mode 1)
    (dolist (binding '(("C-c g t" . goblins-shell) ("C-c g e" . goblins-eshell)
                       ("C-c g d" . goblins-dired)))
      (should (eq (key-binding (kbd (car binding))) (cdr binding)))))
  ;; The sidebar passes the goblin at point and its own daemon's status buffer.
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p"))
    (let (calls)
      (cl-letf (((symbol-function 'goblins-shell) (lambda (&rest args) (push (cons 't args) calls)))
                ((symbol-function 'goblins-eshell) (lambda (&rest args) (push (cons 'e args) calls)))
                ((symbol-function 'goblins-dired) (lambda (&rest args) (push (cons 'd args) calls))))
        (goto-char (point-min))
        (should-error (goblins-sidebar-dired) :type 'user-error)
        (goblins-sidebar-next)
        (goblins-sidebar-terminal)
        (goblins-sidebar-eshell)
        (goblins-sidebar-dired))
      (should (equal (mapcar #'car calls) '(d e t)))
      (dolist (call calls)
        (should (equal (plist-get (nth 1 call) :id) "session-a"))
        (should-not (nth 2 call))
        (should (eq (nth 3 call) source))))))

(ert-deftest goblins-eshell-and-dired-open-in-the-goblins-pinned-directory ()
  (require 'eshell)
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one" :agent_name "gribble")
                               (goblins-test--session "session-b" :agent_name "snaga")
                               (goblins-test--session "session-c" :agent_name "gone" :state "stopped"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (snapshot (buffer-local-value 'goblins--snapshot source))
          eshell listed shown)
      (cl-letf (((symbol-function 'eshell-mode) #'ignore)
                ((symbol-function 'dired-noselect)
                 (lambda (directory) (push directory listed) (current-buffer)))
                ((symbol-function 'goblins-select-goblin) (lambda (_src _id b) (setq shown b))))
        (unwind-protect
            (progn
              ;; Eshell starts in the goblin's directory, pinned to it, and is reused.
              (setq eshell (goblins-eshell (goblins--snapshot-session snapshot "session-a")
                                           nil source))
              (should (eq shown eshell))
              (should (equal (buffer-local-value 'default-directory eshell)
                             "/goblins:gribble:/p/one/"))
              (should (equal (goblins-pin "gribble") '("/tmp/goblins-test" "daemon-a" "session-a")))
              (should (eq (goblins-eshell (goblins--snapshot-session snapshot "session-a") nil source)
                          eshell))
              ;; Dired uses /workspace without a known directory, and the
              ;; session ID when the name is pinned to another goblin.
              (puthash "snaga" '("/tmp/goblins-test" "daemon-a" "old") goblins--pins)
              (goblins-dired (goblins--snapshot-session snapshot "session-b") nil source)
              (should (equal (car listed) "/goblins:session-b:/workspace/"))
              ;; From a /goblins: buffer, its pinned goblin.
              (with-temp-buffer
                (setq default-directory "/goblins:gribble:/tmp/")
                (goblins-dired nil nil source))
              (should (equal (car listed) "/goblins:gribble:/p/one/"))
              (should-error (goblins-dired (goblins--snapshot-session snapshot "session-c") nil source)
                            :type 'user-error))
          (when (buffer-live-p eshell) (kill-buffer eshell)))))))

(ert-deftest goblins-tramp-closes-connections-nothing-uses ()
  (let ((process (start-process "goblins-test-connection" nil "sleep" "60"))
        (buffers nil) closed)
    (cl-letf (((symbol-function 'tramp-get-connection-process) (lambda (_) process))
              ((symbol-function 'tramp-cleanup-connection)
               (lambda (vec &rest _) (push (tramp-file-name-host vec) closed))))
      (unwind-protect
          (let ((use (lambda (name directory)
                       (let ((buffer (get-buffer-create name)))
                         (with-current-buffer buffer (setq default-directory directory))
                         (push buffer buffers)
                         buffer))))
            ;; Hidden, connection and terminal buffers do not keep it open.
            (funcall use " *goblins hidden*" "/goblins:gribble:/tmp/")
            (funcall use "*tramp/goblins gribble*" "/goblins:gribble:/")
            (with-current-buffer (funcall use "goblins-test-term" "/goblins:gribble:/")
              (setq-local ghostel-identity '((kind . goblins-shell))))
            (let ((one (funcall use "goblins-test-one" "/goblins:gribble:/tmp/"))
                  (two (funcall use "goblins-test-two" "/goblins:gribble:/w/")))
              (funcall use "goblins-test-other" "/goblins:snaga:/")
              (should (goblins-tramp--host-in-use-p "gribble"))
              ;; Killing the last buffer that uses the host closes it at once.
              (kill-buffer one)
              (should-not closed)
              (should-not (goblins-tramp--host-in-use-p "gribble" two))
              (kill-buffer two)
              (should (equal closed '("gribble")))
              ;; Never while TRAMP is using the connection.
              (setq closed nil)
              (cl-letf (((symbol-function 'tramp-get-connection-property)
                         (lambda (_ property &rest _) (equal property "locked"))))
                (goblins-tramp--close-unused "gribble"))
              (should-not closed)))
        (delete-process process)
        (mapc #'kill-buffer (seq-filter #'buffer-live-p buffers))))))

(ert-deftest goblins-process-file-passes-what-differs-from-emacss-environment ()
  (let ((process-environment (append '("GIT_LITERAL_PATHSPECS=1" "TERM=xterm" "PATH=/host/bin"
                                       "UNSET_ME" "GIT_LITERAL_PATHSPECS=0")
                                     process-environment))
        (tramp-propagate-emacsclient-tramp nil))
    (let ((env (goblins-tramp--process-environment (tramp-dissect-file-name "/goblins:g:/"))))
      (should (member "GIT_LITERAL_PATHSPECS=1" env))
      (should-not (member "GIT_LITERAL_PATHSPECS=0" env))
      (should (member "TERM=xterm" env))
      (should (member "PAGER=cat" env))
      (should (cl-find-if (lambda (e) (string-prefix-p "INSIDE_EMACS=" e)) env))
      (should-not (cl-find-if (lambda (e) (string-prefix-p "PATH=" e)) env))
      (should-not (cl-find-if (lambda (e) (string-prefix-p "UNSET_ME" e)) env))
      ;; Emacs's own environment stays on the host.
      (should-not (cl-intersection (seq-remove (lambda (e) (string-match-p "\\`\\(TERM\\|PAGER\\)=" e))
                                               env)
                                   (default-toplevel-value 'process-environment)
                                   :test #'equal)))))

(ert-deftest goblins-process-file-uses-an-exec-only-while-tramp-is-busy ()
  (let ((default-directory "/goblins:gribble:/tmp/")
        (busy nil) used)
    (cl-letf (((symbol-function 'goblins-tramp--busy-p) (lambda (_) busy))
              ((symbol-function 'goblins-tramp--process-file)
               (lambda (&rest _) (push 'exec used) 0)))
      (goblins-tramp--sh-process-file (lambda (&rest _) (push 'tramp used) 0) "true")
      (setq busy t)
      (goblins-tramp--sh-process-file (lambda (&rest _) (push 'tramp used) 0) "true"))
    (should (equal used '(exec tramp)))))

(ert-deftest goblins-vc-never-looks-inside-goblins ()
  (should (string-match-p vc-ignore-dir-regexp "/goblins:gribble:/home/x/"))
  (should-not (string-match-p vc-ignore-dir-regexp "/home/x/"))
  (should-not (vc-find-root "/goblins:gribble:/home/x/" ".git")))

(ert-deftest goblins-shell-runs-goblins-shell-program ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :agent_name "gribble"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                              "session-a"))
          argvs shells)
      (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                ((symbol-function 'ghostel-exec)
                 (lambda (_buffer _program args &rest _) (push args argvs))))
        (unwind-protect
            (dolist (program '(nil "fish" ("bash" "--norc")))
              (let ((goblins-shell-program program))
                (push (goblins-shell session #'ignore source) shells)))
          (mapc #'kill-buffer shells)))
      (should (equal (mapcar (lambda (args) (cdr (member "gribble" args))) (reverse argvs))
                     '(nil ("--" "fish") ("--" "bash" "--norc")))))))

(defun goblins-test--terminal-record (id label origin &rest props)
  "A terminal record like the daemon's, with ID, LABEL and ORIGIN."
  (append props (list :id id :name (and (not (equal label "shell")) label) :label label
                      :origin origin :started_at 1 :rows 40 :cols 120 :attached nil)))

(defun goblins-test--terminal-buffer (session id &optional process)
  "A buffer like this Emacs's attachment of terminal ID of goblin SESSION."
  (let ((buffer (generate-new-buffer " *goblins test attached terminal*")))
    (with-current-buffer buffer
      (setq-local ghostel-identity `((kind . goblins-shell) (session . ,session)
                                     (instance . "daemon-a") (terminal . ,id)))
      (setq-local ghostel--process process)
      (setq-local goblins--directory "/tmp/goblins-test")
      (setq-local goblins--terminal-id id)
      (add-hook 'kill-buffer-hook #'goblins-tramp--shell-closed nil t))
    buffer))

(defun goblins-test--terminals-session ()
  (goblins-test--session
   "session-a" :cwd "/p" :agent_name "gribble"
   :terminals (vector (goblins-test--terminal-record "t1" "app" "host")
                      (goblins-test--terminal-record "t2" "shell" "agent"))))

(ert-deftest goblins-sidebar-lists-terminals-of-both-origins-in-the-goblins-block ()
  (goblins-test--sidebar (list (goblins-test--terminals-session)
                               (goblins-test--session "session-b" :cwd "/p"))
    (let ((goblins-agent-icons '((t :svg "terminal.svg" :color "#D97757" :text "✻"))))
      (dolist (view '(all contents))
        (setq goblins--sidebar-view view)
        (goblins--sidebar-render)
        ;; Folded or not, the terminals follow the goblin's lines.
        (should (string-match-p "  › app\n  › shell\n" (goblins-test--sidebar-plain))))
      (setq goblins--sidebar-view 'all)
      (goblins--sidebar-render)
      (should (equal (goblins-test--sidebar-plain)
                     (concat "▾ /p/ !1\n  ✻ gribble\n    shell\n    ! hello (package)\n"
                             "  › app\n  › shell\n  ✻ session-b\n    shell\n")))
      ;; A terminal's icon is dim for the host's and the colour of its
      ;; goblin's icon for the agent's.
      (let ((icon (lambda (terminal)
                    (get-text-property (+ (goblins--sidebar-find (cons 'session-terminal terminal))
                                          2)
                                       'face)))
            (shadow (goblins--icon-color 'shadow)))
        (should (equal (funcall icon '("session-a" . "t1")) (and shadow (list :foreground shadow))))
        (should (equal (funcall icon '("session-a" . "t2")) '(:foreground "#D97757"))))
      ;; Movement stops on terminals, which belong to their goblin.
      (goto-char (point-min))
      (goblins-sidebar-next 2)
      (should (equal (goblins--sidebar-key-at (point)) '(session-terminal "session-a" . "t1")))
      (should (equal (goblins--sidebar-goblin-at-point) (cons source "session-a")))
      (should (equal (goblins--sidebar-directory-at-point) "/p"))
      (goblins-sidebar-next)
      (should (equal (goblins--sidebar-key-at (point)) '(session-terminal "session-a" . "t2")))
      ;; Point stays on its terminal as the sidebar redraws, and when the
      ;; terminal ends it moves to the goblin's name.
      (goblins--sidebar-render)
      (should (equal (goblins--sidebar-key-at (point)) '(session-terminal "session-a" . "t2")))
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session
                                  "session-a" :cwd "/p" :agent_name "gribble"
                                  :terminals (vector (goblins-test--terminal-record
                                                      "t1" "app" "host")))
                                 (goblins-test--session "session-b" :cwd "/p")))))
      (goblins--sidebar-render)
      (should-not (string-match-p "  › shell\n  ✻\\|t2" (buffer-string)))
      (should (equal (goblins--sidebar-key-at (point)) '(id . "session-a"))))))

(ert-deftest goblins-sidebar-terminal-icon-can-be-text ()
  (goblins-test--sidebar (list (goblins-test--terminals-session))
    (let ((goblins-sidebar-terminal-icon '(:text "$")))
      (goblins--sidebar-render)
      (should (string-match-p "^  \\$ app$" (goblins-test--sidebar-plain))))))

(ert-deftest goblins-sidebar-terminal-bars-follow-where-this-emacs-has-them ()
  (goblins-test--sidebar
      (list (goblins-test--session
             "session-a" :cwd "/p"
             :terminals (vector (goblins-test--terminal-record "t1" "one" "host")
                                (goblins-test--terminal-record "t2" "two" "host")
                                (goblins-test--terminal-record "t3" "three" "agent"
                                                               :attached t))))
    (let* ((process (start-process "goblins-test-terminal" nil "sleep" "60"))
           (shown (goblins-test--terminal-buffer "session-a" "t1" process))
           (hidden (goblins-test--terminal-buffer "session-a" "t2" process))
           ;; Its attach client ended: this Emacs no longer has the terminal,
           ;; also while the buffer is displayed.
           (ended (goblins-test--terminal-buffer "session-a" "t3")))
      (unwind-protect
          (save-window-excursion
            (setq goblins--sidebar-view 'all)
            (goblins--sidebar-render)
            (rename-buffer goblins--sidebar-buffer-name)
            (set-window-buffer (selected-window) shown)
            (goblins--sidebar-update-active)
            (let ((bar (lambda (id)
                         (let ((pos (goblins--sidebar-find (cons 'session-terminal
                                                                 (cons "session-a" id)))))
                           (delq nil (mapcar (lambda (o) (and (overlay-get o 'display)
                                                              (get-text-property
                                                               0 'face (overlay-get o 'display))))
                                             (overlays-in pos (+ pos 3))))))))
              ;; Shown beside the sidebar, attached here but hidden, and
              ;; detached or attached somewhere else: no bar.
              (should (equal (funcall bar "t1") '(goblins-sidebar-bar-shown)))
              (should (equal (funcall bar "t2") '(goblins-sidebar-bar-attached)))
              (should-not (funcall bar "t3"))
              (set-window-buffer (selected-window) ended)
              (goblins--sidebar-update-active)
              (should-not (funcall bar "t3"))
              (should (equal (funcall bar "t1") '(goblins-sidebar-bar-attached)))
              (should-not (cl-some (lambda (o) (eq (overlay-get o 'face) 'goblins-sidebar-active))
                                   (overlays-at (goblins--sidebar-find
                                                 '(session-terminal "session-a" . "t3")))))
              (set-window-buffer (selected-window) shown)
              (goblins--sidebar-update-active)
              (should-not (cl-some (lambda (o) (eq (overlay-get o 'face) 'goblins-sidebar-active))
                                   (overlays-at (goblins--sidebar-find
                                                 '(session-terminal "session-a" . "t2")))))
              (should (cl-some (lambda (o) (eq (overlay-get o 'face) 'goblins-sidebar-active))
                               (overlays-at (goblins--sidebar-find
                                             '(session-terminal "session-a" . "t1")))))
              ;; Killing the buffer takes its bar away at once.
              (kill-buffer hidden)
              (goblins--sidebar-update-active)
              (should-not (funcall bar "t2"))))
        (delete-process process)
        (mapc #'kill-buffer (seq-filter #'buffer-live-p (list shown hidden ended)))))))

(ert-deftest goblins-ret-attaches-a-terminal-and-k-closes-it-after-asking ()
  (goblins-test--sidebar (list (goblins-test--terminals-session))
    (setq goblins--sidebar-view 'all)
    (goblins--sidebar-render)
    (goto-char (goblins--sidebar-find '(session-terminal "session-a" . "t1")))
    (let (attached closed prompts (answer nil))
      (cl-letf (((symbol-function 'goblins-terminal-attach)
                 (lambda (&rest args) (setq attached args)))
                ((symbol-function 'goblins--host-call)
                 (lambda (&rest args) (push args closed) nil))
                ((symbol-function 'y-or-n-p)
                 (lambda (prompt) (push prompt prompts) answer)))
        (goblins-sidebar-dwim)
        (should (equal (list (nth 0 attached) (plist-get (nth 1 attached) :id) (nth 2 attached)
                             (nth 3 attached))
                       (list "t1" "session-a" nil source)))
        ;; K asks first, naming the terminal and its goblin.
        (goblins-sidebar-stop)
        (should (equal prompts '("Close terminal app (t1) in gribble? ")))
        (should-not closed)
        (setq answer t)
        (goblins-sidebar-stop)
        (should (equal closed (list (list source 'terminals.close
                                          '(:session "session-a" :terminal "t1")))))
        ;; The default label is the shell's.
        (goto-char (goblins--sidebar-find '(session-terminal "session-a" . "t2")))
        (goblins-sidebar-stop)
        (should (equal (car prompts) "Close terminal shell (t2) in gribble? ")))
      ;; A terminal that ended meanwhile cannot be closed or attached.
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session "session-a" :cwd "/p")))))
      (should-error (goblins-close-terminal source "session-a" "t1") :type 'user-error))))

(defmacro goblins-test--with-terminal-daemon (&rest body)
  "Run BODY, in a sidebar of goblin gribble whose daemon has terminals, with
Ghostel and the daemon stubbed: `calls' records the daemon calls, `execs' the
programs started, each as (ARGS IDENTITY BUFFER)."
  (declare (indent 0))
  `(goblins-test--sidebar (list (goblins-test--session "session-a" :agent_name "gribble"))
     (with-current-buffer source (setq goblins--features '("terminals")))
     (let ((goblins--pins (make-hash-table :test #'equal))
           (session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                               "session-a"))
           (counter 0) calls execs created)
       (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                 ((symbol-function 'ghostel-exec)
                  (lambda (buffer _program args identity)
                    (push (list args identity buffer) execs)
                    (with-current-buffer buffer
                      (setq-local ghostel-identity identity)
                      (setq-local ghostel--process
                                  (make-process :name "goblins-test-attach" :buffer buffer
                                                :command '("sleep" "60") :noquery t)))))
                 ((symbol-function 'goblins--host-call)
                  (lambda (_source method params)
                    (push (cons method params) calls)
                    (when (eq method 'terminals.create)
                      (let ((record (goblins-test--terminal-record
                                     (format "t%d" (cl-incf counter))
                                     (or (plist-get params :name) "shell") "host")))
                        (push record created)
                        record)))))
         (unwind-protect
             (progn ,@body)
           (dolist (exec execs)
             (let ((buffer (nth 2 exec)))
               (when (buffer-live-p buffer)
                 (when-let* ((process (buffer-local-value 'ghostel--process buffer)))
                   (delete-process process))
                 (kill-buffer buffer)))))))))

(ert-deftest goblins-attach-offers-detach-as-a-separate-step ()
  (goblins-test--with-terminal-daemon
    (let (answer prompts)
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session
                                  "session-a" :agent_name "gribble" :terminal_attached t
                                  :terminals [(:id "t1" :label "shell" :attached t)])))))
      (setq session (goblins--snapshot-session
                     (buffer-local-value 'goblins--snapshot source) "session-a"))
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (prompt) (push prompt prompts) answer)))
        (dolist (accept '(nil t))
          (setq answer accept calls nil)
          (should-not (goblins--attach source "session-a" #'ignore))
          (should-not (goblins-terminal-attach "t1" session #'ignore source))
          ;; Yes detaches both, no detaches neither; neither answer starts a client.
          (should-not execs)
          (should (equal (reverse calls)
                         (when accept '((sessions.detach :session "session-a")
                                        (terminals.detach :session "session-a" :terminal "t1"))))))
        (should (equal prompts '("shell is already attached.  Detach it? "
                                 "gribble is already attached.  Detach it? "
                                 "shell is already attached.  Detach it? "
                                 "gribble is already attached.  Detach it? ")))
        ;; After the snapshot becomes free, a second invocation attaches normally.
        (with-current-buffer source
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vector (goblins-test--session
                                    "session-a" :agent_name "gribble" :terminal_attached :json-false
                                    :terminals [(:id "t1" :label "shell" :attached :json-false)])))))
        (setq session (goblins--snapshot-session
                       (buffer-local-value 'goblins--snapshot source) "session-a"))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Unexpected question"))))
          (goblins-open-session source "session-a")
          (let ((terminal (goblins-terminal-attach "t1" session #'ignore source)))
            (should (= (length execs) 2))
            ;; A local buffer wins over the attached flag when shown again.
            (plist-put session :terminal_attached t)
            (plist-put (aref (plist-get session :terminals) 0) :attached t)
            (goblins-open-session source "session-a")
            (should (eq terminal (goblins-terminal-attach "t1" session #'ignore source)))
            (should (= (length execs) 2))))))))

;; Regression tests for #30.
(ert-deftest goblins-dashboard-ret-opens-a-running-goblin ()
  (goblins-test--buffer
    (let ((status (current-buffer))
          (terminal (generate-new-buffer " *goblins test terminal*"))
          (goblins--terminal-buffers (make-hash-table :test #'equal))
          (key (list goblins--directory goblins--instance "session-a"))
          (opened 0))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer status)
            (cl-letf (((symbol-function 'goblins--open-terminal)
                       (lambda (id _name _cwd display)
                         (should (equal id "session-a"))
                         (setq opened (1+ opened))
                         (puthash key terminal goblins--terminal-buffers)
                         (funcall display terminal))))
              ;; Detached: one key attaches it and selects its terminal.
              (goblins-test--goto-agent "session-a")
              (call-interactively (key-binding (kbd "RET")))
              (should (= opened 1))
              (should (eq (window-buffer) terminal))
              (should-not (buffer-local-value 'goblins--details status))
              ;; Attached here: the same terminal, though the daemon says so too.
              (setq goblins--snapshot
                    (list :sessions (vector (goblins-test--session "session-a" :terminal_attached t))
                          :permissions []))
              (goblins--render)
              (select-window (or (get-buffer-window status) (selected-window)))
              (switch-to-buffer status)
              (goblins-test--goto-agent "session-a")
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Nothing to ask"))))
                (call-interactively (key-binding (kbd "RET"))))
              (should (= opened 1))
              (should (eq (window-buffer) terminal))))
        (kill-buffer terminal)))))

(ert-deftest goblins-dashboard-ret-shows-the-details-of-a-finished-goblin ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions (vector (goblins-test--session "session-a" :state "stopped"))
                :permissions []))
    (goblins--render)
    (goblins-test--goto-agent "session-a")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal (seq-take goblins--details 2) '(agent "session-a")))))

(ert-deftest goblins-dashboard-ret-matches-the-sidebar-in-the-workspace ()
  (goblins-test--workspace
      (list (goblins-test--session "session-a" :agent_name "gribble" :terminal_attached t))
    (let ((goblins-request-popups nil) calls attached)
      (with-current-buffer source (goblins--render))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'goblins--host-call)
                 (lambda (_source method params)
                   (push (cons method params) calls)
                   (plist-put (aref (plist-get (buffer-local-value 'goblins--snapshot source)
                                               :sessions) 0)
                              :terminal_attached :json-false)))
                ((symbol-function 'goblins--open-terminal)
                 (lambda (id _name _cwd display)
                   (push id attached)
                   (funcall display (terminal id)))))
        (select-window (goblins--agent-window))
        (switch-to-buffer source)
        (goblins-test--goto-agent "session-a")
        ;; Attached elsewhere: only detached, with the dashboard still selected.
        (goblins-status-dwim)
        (should (equal calls '((sessions.detach :session "session-a"))))
        (should-not attached)
        (should (eq (window-buffer) source))
        ;; The same key again attaches it in the agent window.
        (goblins-status-dwim)
        (should (equal attached '("session-a")))
        (should (eq (window-buffer) (terminal "session-a")))
        (should (eq (selected-window) (goblins--agent-window)))))))

;; Regression test for #23.
(ert-deftest goblins-sidebar-stays-selected-after-detaching-to-attach ()
  (goblins-test--workspace
      (list (goblins-test--session "session-a" :agent_name "gribble" :terminal_attached t)
            (goblins-test--session "session-b" :agent_name "snark" :terminal_attached t))
    (let ((goblins-request-popups nil) calls attached)
      (cl-flet ((snapshot (attached)
                  (with-current-buffer source
                    (setq goblins--snapshot
                          (plist-put goblins--snapshot :sessions
                                     (vector (goblins-test--session
                                              "session-a" :agent_name "gribble" :terminal_attached t)
                                             (goblins-test--session
                                              "session-b" :agent_name "snark"
                                              :terminal_attached attached)))))
                  (with-current-buffer sidebar (goblins--sidebar-render))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'goblins--host-call)
                   (lambda (_source method params)
                     (push (cons method params) calls)
                     (snapshot :json-false)))
                  ((symbol-function 'goblins--open-terminal)
                   (lambda (id _name _cwd display)
                     (push id attached)
                     (funcall display (terminal id)))))
          ;; First with no goblin selected, then with this one already selected.
          (dotimes (_ 2)
            (snapshot t)
            (setq calls nil)
            (select-window (get-buffer-window sidebar))
            (goto-char (goblins--sidebar-find '(id . "session-b")))
            (goblins-sidebar-dwim)
            (should (equal calls '((sessions.detach :session "session-b"))))
            (should-not attached)
            (should (eq (window-buffer) sidebar))
            (should (equal (get-text-property (window-point) 'goblins-id) "session-b")))
          ;; The same key again attaches it and moves to its terminal.
          (goblins-sidebar-dwim)
          (should (equal attached '("session-b")))
          (should (eq (window-buffer) (terminal "session-b")))
          ;; Without a sidebar entry the switch closes the sidebar.
          (let ((goblins-workspace-buffer-alist
                 (assq-delete-all 'sidebar (copy-sequence goblins-workspace-buffer-alist))))
            (select-window (goblins--sidebar-window))
            (goto-char (goblins--sidebar-find '(id . "session-a")))
            (goblins-sidebar-dwim)
            (should-not (goblins--sidebar-window))
            (should (eq (selected-window) (goblins--agent-window)))))))))

(ert-deftest goblins-shell-creates-a-terminal-and-attaches-it ()
  (goblins-test--with-terminal-daemon
    (dolist (program '(nil "fish" ("bash" "--norc")))
      (let ((goblins-shell-program program))
        (goblins-shell session #'ignore source)))
    (should (equal (mapcar (lambda (call) (cons (car call) (cdr call))) (reverse calls))
                   '((terminals.create :session "session-a")
                     (terminals.create :session "session-a" :argv ["fish"])
                     (terminals.create :session "session-a" :argv ["bash" "--norc"]))))
    (should (equal (mapcar #'car (reverse execs))
                   '(("--state-dir" "/tmp/goblins-test" "terminal" "attach" "session-a" "t1")
                     ("--state-dir" "/tmp/goblins-test" "terminal" "attach" "session-a" "t2")
                     ("--state-dir" "/tmp/goblins-test" "terminal" "attach" "session-a" "t3"))))
    (let* ((exec (car (last execs)))
           (buffer (nth 2 exec)))
      (should (equal (nth 1 exec)
                     '((kind . goblins-shell) (session . "session-a") (instance . "daemon-a")
                       (directory . "/tmp/goblins-test") (host . "gribble") (terminal . "t1"))))
      (should (equal (buffer-name buffer) "*Goblin terminal: gribble shell*"))
      (with-current-buffer buffer
        (should (equal goblins--terminal-id "t1"))
        (should-not goblins--shell-number)
        ;; An ended terminal's buffer is kept, with its last screen.
        (should (local-variable-p 'ghostel-kill-buffer-on-exit))
        (should-not ghostel-kill-buffer-on-exit)
        ;; Shells keep their TRAMP directory.
        (should (equal default-directory "/goblins:gribble:/"))))
    ;; The goblin's sidebar tracks this Emacs's buffer for the terminal.
    (should (eq (goblins--session-terminal-buffer source "session-a" "t1") (nth 2 (car (last execs)))))
    (should-not (goblins--session-terminal-buffer source "session-a" "t9"))
    (should-not (goblins--session-terminal-buffer source "session-b" "t1"))))

(ert-deftest goblins-killing-a-terminal-buffer-detaches-without-closing ()
  (goblins-test--with-terminal-daemon
    (let* ((buffer (goblins-shell session #'ignore source))
           (process (buffer-local-value 'ghostel--process buffer)))
      (should (process-live-p process))
      (kill-buffer buffer)
      ;; Killing the buffer ends its attach client; the terminal is not closed.
      (goblins-test--wait (lambda () (not (process-live-p process))))
      (should-not (cl-find 'terminals.close calls :key #'car))
      (should-not (goblins--session-terminal-buffer source "session-a" "t1")))))

;;;; Closing a buffer whose attachment was detached

(defmacro goblins-test--detach (&rest body)
  "Run BODY with a connected status buffer `status' of /tmp/goblins-test and
daemon-a, an agent buffer `agent' of session-a, a terminal buffer `terminal'
of its terminal t1 and `jsonrpc-async-request' stubbed: `requests' holds each
request as (METHOD PARAMS SUCCESS ERROR), newest first."
  (declare (indent 0))
  `(let ((status (get-buffer-create "*Goblins: /tmp/goblins-test*"))
         (agent (generate-new-buffer " *goblins test agent*"))
         (terminal (goblins-test--terminal-buffer "session-a" "t1"))
         (goblins-kill-buffer-on-detach t)
         requests)
     (unwind-protect
         (progn
           (with-current-buffer status
             (goblins-status-mode)
             (setq goblins--directory "/tmp/goblins-test"
                   goblins--instance "daemon-a"
                   goblins--connection 'connection))
           (with-current-buffer agent
             (setq-local goblins--session-key '("/tmp/goblins-test" "daemon-a" "session-a")))
           (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                     ((symbol-function 'jsonrpc-async-request)
                      (lambda (connection method params &rest args)
                        (should (eq connection 'connection))
                        (push (list method params (plist-get args :success-fn)
                                    (plist-get args :error-fn))
                              requests))))
             ,@body))
       (with-current-buffer status (setq goblins--connection nil))
       (dolist (buffer (list status agent terminal))
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest goblins-a-detached-agent-buffer-closes ()
  (goblins-test--detach
    (goblins--terminal-exited agent "finished\n")
    (should (equal (mapcar (lambda (r) (seq-take r 2)) requests)
                   '((sessions.get (:session "session-a")))))
    (funcall (nth 2 (car requests)) (goblins-test--session "session-a"))
    (should-not (buffer-live-p agent))))

(ert-deftest goblins-an-agent-buffer-whose-goblin-ended-is-kept ()
  (dolist (state '("stopped" "failed"))
    (goblins-test--detach
      (goblins--terminal-exited agent "finished\n")
      (funcall (nth 2 (car requests)) (goblins-test--session "session-a" :state state))
      (should (buffer-live-p agent))))
  ;; A released goblin is unknown to the daemon, which keeps the connection.
  (goblins-test--detach
    (cl-letf (((symbol-function 'goblins--fail) (lambda (&rest _) (error "Connection failed"))))
      (goblins--terminal-exited agent "finished\n")
      (funcall (nth 3 (car requests)) '(:code -32004 :message "no such session")))
    (should (buffer-live-p agent))
    (should (eq (buffer-local-value 'goblins--connection status) 'connection))))

(ert-deftest goblins-an-agent-buffer-whose-goblin-was-killed-closes ()
  ;; The client of a killed goblin rarely exits 0.
  (dolist (event '("finished\n" "exited abnormally with code 1\n"))
    (goblins-test--detach
      (goblins--terminal-exited agent event)
      (funcall (nth 2 (car requests))
               (goblins-test--session "session-a" :state "stopped"
                                      :stop_reason "stopped by host"))
      (should-not (buffer-live-p agent)))))

(ert-deftest goblins-an-agent-buffer-whose-client-failed-is-kept ()
  (goblins-test--detach
    (goblins--terminal-exited agent "exited abnormally with code 1\n")
    (funcall (nth 2 (car requests)) (goblins-test--session "session-a"))
    (should (buffer-live-p agent))))

(ert-deftest goblins-an-agent-buffer-is-kept-without-a-daemon ()
  ;; A disconnected daemon, another instance or the option off.
  (goblins-test--detach
    (with-current-buffer status (setq goblins--connection nil))
    (goblins--terminal-exited agent "finished\n")
    (with-current-buffer status (setq goblins--connection 'connection goblins--instance "daemon-b"))
    (goblins--terminal-exited agent "finished\n")
    (with-current-buffer status (setq goblins--instance "daemon-a"))
    (let ((goblins-kill-buffer-on-detach nil))
      (goblins--terminal-exited agent "finished\n"))
    (should-not requests)
    (should (buffer-live-p agent))))

(ert-deftest goblins-an-answer-on-a-replaced-connection-keeps-the-buffer ()
  (dolist (connection '(nil other))
    (goblins-test--detach
      (goblins--terminal-exited agent "finished\n")
      (goblins-tramp--shell-exited terminal "finished\n")
      (with-current-buffer status (setq goblins--connection connection))
      (should (length= requests 1))
      (funcall (nth 2 (car requests)) (goblins-test--session "session-a"))
      (should (length= requests 2))
      (funcall (nth 2 (car requests))
               (list :terminals (vector (goblins-test--terminal-record
                                         "t1" "app" "host" :attached :json-false))))
      (should (buffer-live-p agent))
      (should (buffer-live-p terminal)))))

(ert-deftest goblins-a-detached-buffer-honors-the-users-kill-queries ()
  (goblins-test--detach
    (with-current-buffer agent
      (add-hook 'kill-buffer-query-functions #'ignore nil t))
    (goblins--terminal-exited agent "finished\n")
    (funcall (nth 2 (car requests)) (goblins-test--session "session-a"))
    (should (buffer-live-p agent))
    (with-current-buffer agent
      (remove-hook 'kill-buffer-query-functions #'ignore t))))

(ert-deftest goblins-an-agent-buffer-killed-before-the-answer-stays-killed ()
  (goblins-test--detach
    (goblins--terminal-exited agent "finished\n")
    (kill-buffer agent)
    (funcall (nth 2 (car requests)) (goblins-test--session "session-a"))
    (should-not (buffer-live-p agent))))

(ert-deftest goblins-a-detached-terminal-buffer-closes ()
  (goblins-test--detach
    (goblins-tramp--shell-exited terminal "finished\n")
    (should (equal (mapcar (lambda (r) (seq-take r 2)) requests)
                   '((terminals.list (:session "session-a")))))
    (funcall (nth 2 (car requests))
             (list :terminals (vector (goblins-test--terminal-record "t2" "shell" "host"
                                                                     :attached :json-false)
                                      (goblins-test--terminal-record "t1" "app" "host"
                                                                     :attached :json-false))))
    (should-not (buffer-live-p terminal))))

(ert-deftest goblins-a-terminal-buffer-whose-terminal-ended-is-kept ()
  ;; An ended terminal stays attached while listed, then leaves the list.
  ;; Only an explicit false is a detach, as for the CLI.
  (dolist (terminals (list (vector (goblins-test--terminal-record "t1" "app" "host" :attached t))
                           (vector (goblins-test--terminal-record "t1" "app" "host"))
                           (vector (goblins-test--terminal-record "t2" "app" "host"
                                                                  :attached :json-false))
                           []))
    (goblins-test--detach
      (goblins-tramp--shell-exited terminal "finished\n")
      (funcall (nth 2 (car requests)) (list :terminals terminals))
      (should (buffer-live-p terminal)))))

(ert-deftest goblins-a-terminal-buffer-is-kept-without-a-clean-exit-or-daemon ()
  (goblins-test--detach
    (goblins-tramp--shell-exited terminal "exited abnormally with code 255\n")
    (let ((goblins-kill-buffer-on-detach nil))
      (goblins-tramp--shell-exited terminal "finished\n"))
    (with-current-buffer status (setq goblins--connection nil))
    (goblins-tramp--shell-exited terminal "finished\n")
    (should-not requests)
    (with-current-buffer status (setq goblins--connection 'connection))
    ;; An exec shell is never detached; a request error keeps the buffer.
    (with-current-buffer terminal (setq goblins--terminal-id nil))
    (goblins-tramp--shell-exited terminal "finished\n")
    (should-not requests)
    (with-current-buffer terminal (setq goblins--terminal-id "t1"))
    (goblins-tramp--shell-exited terminal "finished\n")
    (funcall (nth 3 (car requests)) '(:code -32004 :message "no such session"))
    (should (buffer-live-p terminal))))

(ert-deftest goblins-shell-cleans-up-its-terminal-when-attaching-fails ()
  (goblins-test--with-terminal-daemon
    (cl-letf (((symbol-function 'ghostel-exec) (lambda (&rest _) (error "No module"))))
      (should-error (goblins-shell session #'ignore source)))
    (should (equal (mapcar #'car (reverse calls)) '(terminals.create terminals.close)))
    (should (equal (cdr (car calls)) '(:session "session-a" :terminal "t1")))
    (should-not (cl-some (lambda (b) (string-match-p "Goblin terminal" (buffer-name b)))
                         (buffer-list)))))

(ert-deftest goblins-terminal-reads-a-command-line-and-a-name ()
  (goblins-test--with-terminal-daemon
    (let ((answers nil))
      (cl-letf (((symbol-function 'goblins-tramp--goblin) (lambda (&rest _) (cons source session)))
                ((symbol-function 'read-string)
                 (lambda (&rest _) (pop answers))))
        ;; Split like a shell, without running one.
        (setq answers '("gradle run --args='a b' \"c d\"" "app"))
        (call-interactively #'goblins-terminal)
        ;; An empty line is the sandbox's shell; an empty name is none.
        (setq answers '("" ""))
        (call-interactively #'goblins-terminal)
        (setq answers '("  " "x"))
        (call-interactively #'goblins-terminal))
      (should (equal (mapcar (lambda (call) (cons (car call) (cdr call))) (reverse calls))
                     '((terminals.create :session "session-a"
                                         :argv ["gradle" "run" "--args=a b" "c d"] :name "app")
                       (terminals.create :session "session-a")
                       (terminals.create :session "session-a" :name "x"))))
      (should (equal (mapcar #'buffer-name (mapcar (lambda (e) (nth 2 e)) (reverse execs)))
                     '("*Goblin terminal: gribble app*" "*Goblin terminal: gribble shell*"
                       "*Goblin terminal: gribble x*"))))))

(ert-deftest goblins-terminal-commands-need-a-daemon-with-terminals ()
  (goblins-test--with-terminal-daemon
    (with-current-buffer source (setq goblins--features '("exec")))
    (cl-letf (((symbol-function 'goblins-tramp--goblin) (lambda (&rest _) (cons source session))))
      (should-error (call-interactively #'goblins-terminal) :type 'user-error)
      (should-error (call-interactively #'goblins-terminal-attach) :type 'user-error)
      (should-error (goblins-terminal-attach "t1" session nil source) :type 'user-error))
    (should-not calls)
    ;; goblins-shell falls back to the exec shell.
    (goblins-shell session #'ignore source)
    (should (equal (car (car execs))
                   '("--state-dir" "/tmp/goblins-test" "exec" "-t" "--instance" "daemon-a"
                     "--session" "session-a" "gribble")))
    (should-not calls)))

(ert-deftest goblins-terminal-attach-chooses-with-completion-and-shows-an-existing-buffer ()
  (goblins-test--with-terminal-daemon
    (with-current-buffer source
      (setq goblins--snapshot
            (plist-put goblins--snapshot :sessions
                       (vector (goblins-test--session
                                "session-a" :agent_name "gribble"
                                :terminals (vector (goblins-test--terminal-record
                                                    "t1" "app" "host" :attached t)
                                                   (goblins-test--terminal-record
                                                    "t2" "shell" "agent")))))))
    (setq session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                             "session-a"))
    (let (candidates annotations choice shown)
      (cl-letf (((symbol-function 'goblins-tramp--goblin) (lambda (&rest _) (cons source session)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (let ((all (all-completions "" collection)))
                     (setq candidates all
                           annotations (mapcar (lambda (c)
                                                 (funcall (completion-metadata-get
                                                           (completion-metadata "" collection nil)
                                                           'annotation-function)
                                                          c))
                                               all))
                     choice))))
        (setq choice "shell (t2)")
        (call-interactively #'goblins-terminal-attach)
        (should (equal candidates '("app (t1)" "shell (t2)")))
        (should (equal annotations '("  host, attached" "  agent")))
        (should (equal (car (car execs))
                       '("--state-dir" "/tmp/goblins-test" "terminal" "attach" "session-a" "t2")))
        ;; The terminal this Emacs has is shown again, not attached twice.
        (let ((buffer (nth 2 (car execs))))
          (cl-letf (((symbol-function 'goblins-select-goblin)
                     (lambda (_source id right &rest _) (setq shown (list id right)))))
            (should (eq (goblins-terminal-attach "t2" session nil source) buffer)))
          (should (equal shown (list "session-a" buffer)))
          (should (= (length execs) 1)))))
    ;; A terminal that is gone cannot be attached.
    (should-error (goblins-terminal-attach "t9" session #'ignore source) :type 'user-error)))

(defmacro goblins-test--with-bridge (&rest body)
  "Run BODY with Ghostel's bridged-terminal functions stubbed.
`calls' records them in order, as (FUNCTION ARGUMENT); `buffer' is a buffer
whose bridge is `process', a live process, waiting for its snapshot frame."
  (declare (indent 0))
  `(let ((buffer (generate-new-buffer " *goblins test bridge*"))
         calls)
     (cl-letf (((symbol-function 'ghostel-restore-snapshot)
                (lambda (data) (push (list 'restore data) calls)))
               ((symbol-function 'ghostel-set-size)
                (lambda (size) (push (list 'size size) calls)))
               ((symbol-function 'ghostel-write-output)
                (lambda (bytes &rest _) (push (list 'write bytes) calls)))
               ((symbol-function 'ghostel-fit-window)
                (lambda (window) (push (list 'fit window) calls)))
               ((symbol-function 'ghostel-end-terminal)
                (lambda () (push (list 'end nil) calls))))
       (let ((process (make-process :name "goblins-test-bridge" :buffer buffer
                                    :command '("sleep" "60") :noquery t)))
         (unwind-protect
             (progn
               (with-current-buffer buffer
                 (setq goblins--bridge process
                       goblins--bridge-size '(80 . 24)
                       goblins--bridge-header (list nil nil 0)))
               ,@body)
           (delete-process process)
           (kill-buffer buffer))))))

(ert-deftest goblins-bridge-reads-a-snapshot-frame-split-across-chunks ()
  (goblins-test--with-bridge
    ;; The length itself is split, and live output follows the snapshot in
    ;; the same chunk.
    (dolist (chunk '("\0\0" "\0\4SN" "APlive1" "live2"))
      (goblins--bridge-filter process (encode-coding-string chunk 'binary)))
    (should (equal (reverse calls)
                   '((restore "SNAP") (size (80 . 24)) (write "live1") (write "live2"))))
    (should-not (buffer-local-value 'goblins--bridge-header buffer))))

(ert-deftest goblins-a-bridged-terminal-is-live-while-its-attach-command-runs ()
  ;; A bridged terminal has no Ghostel process: presets must still see it
  ;; running.
  (goblins-test--with-bridge
    (should (goblins--terminal-live-p buffer))
    (delete-process process)
    (should-not (goblins--terminal-live-p buffer))))

(ert-deftest goblins-bridge-restores-nothing-for-an-empty-snapshot ()
  (goblins-test--with-bridge
    (goblins--bridge-filter process "\0\0\0\0hello")
    (should (equal (reverse calls) '((size (80 . 24)) (write "hello"))))))

(ert-deftest goblins-bridge-writes-nothing-for-a-frame-that-ends-its-chunk ()
  (goblins-test--with-bridge
    (goblins--bridge-filter process "\0\0\0\1X")
    (should (equal (reverse calls) '((restore "X") (size (80 . 24)))))
    ;; A snapshot frame of 256 bytes and more.
    (with-current-buffer buffer (setq goblins--bridge-header (list nil nil 0)))
    (setq calls nil)
    (let ((snapshot (make-string 300 ?s)))
      (goblins--bridge-filter process (concat "\0\0\1\54" snapshot)))
    (should (equal (reverse calls) `((restore ,(make-string 300 ?s)) (size (80 . 24)))))))

(ert-deftest goblins-bridge-asks-the-daemon-before-resizing ()
  (goblins-test--with-bridge
    (let ((source (generate-new-buffer " *goblins test source*"))
          (windows '(80 . 24))
          requests replies made)
      (unwind-protect
          (cl-letf (((symbol-function 'jsonrpc-running-p) (lambda (_) t))
                    (goblins--rpc-lanes (make-hash-table :test #'eq))
                    ((symbol-function 'jsonrpc-async-request)
                     (lambda (_connection method params &rest keys)
                       (push (list method params) requests)
                       (push keys replies)))
                    ((symbol-function 'get-buffer-window) (lambda (&rest _) 'window))
                    ;; Fitting asks for the size the windows have now.
                    ((symbol-function 'ghostel-fit-window)
                     (lambda (_window)
                       (push (list 'fit windows) calls)
                       (funcall (plist-get made :resize) windows))))
            (with-current-buffer source (setq-local goblins--connection 'connection))
            (with-current-buffer buffer
              (let ((resize (lambda (size)
                              (list 'terminals.resize
                                    (list :rows (cdr size) :cols (car size))))))
                (setq made (list :resize (lambda (size)
                                           (goblins--bridge-resize source resize size))))
                ;; Before the snapshot only the attachment's own size counts:
                ;; nothing is asked, also for an attachment that is refused.
                (goblins--bridge-resize source resize '(100 . 30))
                (should-not requests)
                (should-not calls)
                ;; Once restored, the terminal fits the windows.
                (setq windows '(100 . 30))
                (goblins--bridge-filter process "\0\0\0\0")
                (should (equal requests '((terminals.resize (:rows 30 :cols 100)))))
                (should (equal (reverse calls) '((size (80 . 24)) (fit (100 . 30)))))
                ;; The windows go back to the old size before the daemon
                ;; answers: one request at a time, and the answer refits.
                (setq calls nil windows '(80 . 24))
                (goblins--bridge-resize source resize '(80 . 24))
                (should (= (length requests) 1))
                (should-not calls)
                (funcall (plist-get (pop replies) :success-fn) '(:accepted t))
                (should (equal (reverse calls) '((size (100 . 30)) (fit (80 . 24)))))
                (should (equal requests '((terminals.resize (:rows 24 :cols 80))
                                          (terminals.resize (:rows 30 :cols 100)))))
                ;; A refused request keeps the size and does not refit.
                (setq calls nil)
                (funcall (plist-get (pop replies) :error-fn) '(:message "no"))
                (should-not calls)
                (should (equal goblins--bridge-size '(100 . 30)))
                ;; The size the daemon has is only applied.
                (goblins--bridge-resize source resize '(100 . 30))
                (should (equal calls '((size (100 . 30)))))
                ;; A request whose sending fails does not block later ones.
                (setq calls nil requests nil)
                (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                          ((symbol-function 'jsonrpc-async-request)
                           (lambda (&rest _) (error "Process goblins not running"))))
                  (goblins--bridge-resize source resize '(90 . 20)))
                (should-not goblins--bridge-resizing)
                (should-not calls)
                (goblins--bridge-resize source resize '(90 . 20))
                (should (equal requests '((terminals.resize (:rows 20 :cols 90)))))
                (funcall (plist-get (pop replies) :error-fn) '(:message "no"))
                ;; Without a connection nothing is asked.
                (setq calls nil requests nil)
                (with-current-buffer source (setq goblins--connection nil))
                (goblins--bridge-resize source resize '(90 . 20))
                (should-not requests)
                (should-not calls))))
        (kill-buffer source)))))

(defmacro goblins-test--falling-back (&rest body)
  "Run BODY in `goblins-test--with-bridge' with a bridge that cannot restore.
`source' is its status buffer, `replies' the pending requests' keyword
arguments, newest first, `messages' and `execs' what was shown and run.
Call `poll' with the expected delay to fire the next fallback timer."
  (declare (indent 0))
  `(goblins-test--with-bridge
     (let ((source (generate-new-buffer " *goblins test source*"))
           (goblins-terminal-snapshot t)
           requests replies messages execs timers)
       (unwind-protect
           (cl-letf (((symbol-function 'ghostel-restore-snapshot)
                      (lambda (_) (error "UnsupportedVersion")))
                     ((symbol-function 'run-at-time)
                      (lambda (delay repeat callback)
                        (should-not repeat)
                        (push (cons delay callback) timers)))
                     ((symbol-function 'jsonrpc-running-p) (lambda (_) t))
                     (goblins--rpc-lanes (make-hash-table :test #'eq))
                     ((symbol-function 'jsonrpc-async-request)
                      (lambda (_connection method params &rest keys)
                        (push (list method params) requests)
                        (push keys replies)))
                     ((symbol-function 'message)
                      (lambda (format &rest args) (push (apply #'format format args) messages)))
                     ((symbol-function 'ghostel-exec)
                      (lambda (buffer program args identity)
                        (push (list buffer program args identity default-directory) execs))))
             (with-current-buffer source (setq-local goblins--connection 'connection))
             (with-current-buffer buffer (setq default-directory "/goblins:gribble:/"))
             (process-put process 'goblins-fallback
                          (list "goblins" '("terminal" "attach" "a" "t1") '((kind . goblins-shell))
                                source
                                (lambda ()
                                  (list 'terminals.list '(:session "a")
                                        (lambda (result) (eq (plist-get result :attached) t))))))
             (goblins--bridge-filter process "\0\0\0\2XYlive")
             (goblins--bridge-filter process "more")
             (cl-flet ((poll (delay)
                         (should-not replies)
                         (should (equal (mapcar #'car timers) (list delay)))
                         (funcall (cdr (pop timers)))
                         (should (= (length replies) 1))
                         (should-not timers)))
               ,@body
               (should-not timers)))
         (kill-buffer source)))))

(ert-deftest goblins-bridge-falls-back-to-a-redraw-when-ghostel-cannot-restore ()
  (goblins-test--falling-back
    ;; Nothing is drawn into the unrestored terminal, the command, whose end
    ;; detaches, is stopped, and the user is told why.
    (should-not calls)
    (should-not (process-live-p process))
    (should (string-match-p "cannot restore .*(UnsupportedVersion).*redraw" (car messages)))
    ;; The daemon is asked, not from the filter and without waiting for it.
    (should-not requests)
    (poll 0)
    (should (equal requests '((terminals.list (:session "a")))))
    ;; Still attached: asked again after a while.
    (funcall (plist-get (pop replies) :success-fn) '(:attached t))
    (should-not execs)
    (poll 0.2)
    ;; A failed request counts as attached.
    (funcall (plist-get (pop replies) :error-fn) '(:message "lost"))
    (poll 0.2)
    (funcall (plist-get (pop replies) :timeout-fn))
    (poll 0.2)
    (should-not execs)
    ;; Detached: the same buffer attaches again without --snapshot, from a
    ;; local directory, and keeps its own.
    (funcall (plist-get (pop replies) :success-fn) '(:attached :false))
    (should (equal execs (list (list buffer "goblins" '("terminal" "attach" "a" "t1")
                                     '((kind . goblins-shell)) (expand-file-name "~/")))))
    (should (equal (buffer-local-value 'default-directory buffer) "/goblins:gribble:/"))
    (should-not (buffer-local-value 'goblins--bridge buffer))
    ;; The bridge's end neither ended the terminal nor ran exit hooks.
    (should-not (assq 'end calls))))

(ert-deftest goblins-bridge-fallback-stops-with-its-buffer ()
  (goblins-test--falling-back
    (poll 0)
    (kill-buffer buffer)
    (funcall (plist-get (pop replies) :success-fn) '(:attached :false))
    (should-not execs)
    (should-not replies)
    (setq buffer (generate-new-buffer " *goblins test bridge*"))))

(ert-deftest goblins-bridge-fallback-applies-to-its-own-attachment ()
  (goblins-test--falling-back
    (poll 0)
    ;; Another attachment starts as a snapshot attachment again.
    (let ((other (generate-new-buffer " *goblins test other*"))
          bridged)
      (unwind-protect
          (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                    ((symbol-function 'ghostel-make-terminal)
                     (lambda (&rest _) (setq bridged t) (error "Stop here"))))
            (should-error (goblins--run-attach other "goblins" '("attach" "b") nil source
                                               #'ignore #'ignore))
            (should bridged)
            (should-not execs))
        (kill-buffer other)))))

(ert-deftest goblins-bridge-ends-only-after-both-of-its-processes ()
  (dolist (order '((command stderr) (stderr command)))
    (let ((buffer (generate-new-buffer " *goblins test bridge*"))
          (errors (generate-new-buffer " *goblins test stderr*"))
          written exits)
      (cl-letf (((symbol-function 'ghostel-end-terminal) (lambda () (push 'end written)))
                ((symbol-function 'ghostel-write-output)
                 (lambda (bytes &rest _) (push bytes written))))
        (unwind-protect
            (let ((command (make-process :name "goblins-test-command" :buffer buffer
                                         :command '("true") :noquery t :sentinel #'ignore))
                  (stderr (make-pipe-process :name "goblins-test-stderr" :buffer errors
                                             :noquery t :sentinel #'ignore)))
              (with-current-buffer errors (insert "refused\n"))
              (delete-process stderr)
              (goblins-test--wait (lambda () (not (process-live-p command))))
              (process-put command 'goblins-stderr stderr)
              (process-put stderr 'goblins-terminal buffer)
              (process-put stderr 'goblins-command command)
              (with-current-buffer buffer
                (setq goblins--bridge command
                      ;; The command ended in the middle of a frame.
                      goblins--bridge-header (list (list "\0\0\1\0partial") 260 11))
                (setq-local ghostel-exit-functions
                            (list (lambda (_buffer event) (push event exits)))))
              (let ((processes `((command . ,command) (stderr . ,stderr))))
                ;; Whichever sentinel runs first, the terminal waits for the
                ;; other.
                (goblins--bridge-sentinel (alist-get (car order) processes) "first\n")
                (should-not written)
                (should (buffer-local-value 'goblins--bridge-header buffer))
                (goblins--bridge-sentinel (alist-get (cadr order) processes) "second\n")
                (should (equal (length written) 2))
                (should-not (buffer-local-value 'goblins--bridge-header buffer))
                (should (string-match-p "\r\nrefused\r\n\\[Process exited\\]" (car written)))
                (should (equal exits (list (if (eq (car order) 'command) "first\n" "second\n"))))))
          (kill-buffer buffer)
          (kill-buffer errors))))))

(ert-deftest goblins-bridge-runs-the-snapshot-command-and-shows-why-it-ended ()
  (let ((goblins-terminal-snapshot t)
        (buffer (generate-new-buffer " *goblins test bridge*"))
        written made exits ended)
    (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
              ((symbol-function 'ghostel-make-terminal)
               (lambda (buffer &rest keys) (setq made keys) buffer))
              ((symbol-function 'ghostel-terminal-size) (lambda () '(100 . 30)))
              ((symbol-function 'ghostel-set-size) #'ignore)
              ((symbol-function 'ghostel-fit-window) #'ignore)
              ((symbol-function 'ghostel-restore-snapshot) #'ignore)
              ((symbol-function 'ghostel-write-output)
               (lambda (bytes &rest _) (push bytes written)))
              ((symbol-function 'ghostel-end-terminal) (lambda () (setq ended t))))
      (unwind-protect
          (with-current-buffer buffer
            (setq-local ghostel-exit-functions
                        (list (lambda (buffer event) (push (list buffer event) exits))))
            ;; sh gets the snapshot arguments as $0 and on.
            (goblins--run-attach
             buffer "sh"
             (list "-c" "printf '\\000\\000\\000\\000out'; printf '%s %s %s\\n' \"$0\" \"$1\" \"$2\" >&2; echo refused >&2; exit 3")
             '((kind . goblins-shell) (session . "session-a"))
             nil #'ignore #'ignore)
            (should (equal ghostel-identity '((kind . goblins-shell) (session . "session-a"))))
            (should (plist-get made :send))
            (should (plist-get made :resize))
            (goblins-test--wait (lambda () exits))
            (should ended)
            (should (equal (car (last written)) "out"))
            (should (string-match-p "\r\n--snapshot --size 30x100\r\nrefused\r\n\\[Process exited\\]"
                                    (car written)))
            (should (equal exits (list (list buffer "exited abnormally with code 3\n"))))
            (should-not (process-live-p (goblins--terminal-process)))
            ;; Typing into the ended terminal sends nothing.
            (funcall (plist-get made :send) "x"))
        (kill-buffer buffer)))))

(ert-deftest goblins-require-ghostel-names-the-version-snapshots-need ()
  (skip-unless (and (require 'ghostel nil t) (require 'ghostel-module nil t)))
  (let ((goblins-terminal-snapshot t))
    (goblins--require-ghostel t)
    (cl-letf (((symbol-function 'ghostel-restore-snapshot) nil))
      (should (string-match-p "snapshot.* requires Ghostel 0\\.65 or later\\'"
                              (cadr (should-error (goblins--require-ghostel t)
                                                  :type 'user-error))))
      ;; Only attaching needs it.
      (goblins--require-ghostel))
    (let ((goblins-terminal-snapshot nil))
      (cl-letf (((symbol-function 'ghostel-restore-snapshot) nil))
        (goblins--require-ghostel t)))))

(ert-deftest goblins-shell-without-terminals-needs-no-snapshot-ghostel ()
  (skip-unless (and (require 'ghostel nil t) (require 'ghostel-module nil t)))
  (goblins-test--sidebar (list (goblins-test--session "session-a" :agent_name "gribble"))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (goblins-terminal-snapshot t)
          (session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                              "session-a"))
          execs calls)
      (cl-letf (((symbol-function 'ghostel-restore-snapshot) nil)
                ((symbol-function 'ghostel-exec)
                 (lambda (_buffer _program args &rest _) (push args execs)))
                ((symbol-function 'goblins--host-call)
                 (lambda (_source method &rest _) (push method calls))))
        ;; The exec shell runs in Ghostel's own terminal.
        (kill-buffer (goblins-shell session #'ignore source))
        (should (member "exec" (car execs)))
        ;; A daemon with terminals would attach one: refused before one is
        ;; created.
        (with-current-buffer source (setq goblins--features '("terminals")))
        (should-error (goblins-shell session #'ignore source) :type 'user-error)
        (should-not calls)))))

(ert-deftest goblins-terminal-attach-with-snapshots-bridges-the-cli ()
  (goblins-test--with-terminal-daemon
    (let ((goblins-terminal-snapshot t)
          (make-process (symbol-function 'make-process))
          commands requests made)
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session
                                  "session-a" :agent_name "gribble"
                                  :terminals (vector (goblins-test--terminal-record
                                                      "t1" "app" "host"))))))
        (setq-local goblins--connection 'connection))
      (setq session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                               "session-a"))
      (cl-letf (((symbol-function 'ghostel-make-terminal)
                 (lambda (buffer &rest keys) (setq made keys) buffer))
                ((symbol-function 'ghostel-terminal-size) (lambda () '(120 . 40)))
                ((symbol-function 'jsonrpc-running-p) (lambda (_) t))
                (goblins--rpc-lanes (make-hash-table :test #'eq))
                ((symbol-function 'jsonrpc-async-request)
                 (lambda (_connection method params &rest _) (push (list method params) requests)))
                ((symbol-function 'make-process)
                 (lambda (&rest plist)
                   (if (plist-get plist :filter)
                       (progn (push (plist-get plist :command) commands)
                              (funcall make-process :name "goblins-test-attach"
                                       :buffer (plist-get plist :buffer)
                                       :command '("sleep" "60") :noquery t))
                     (apply make-process plist)))))
        (let ((buffer (goblins-terminal-attach "t1" session #'ignore source)))
          (unwind-protect
              (progn
                (should (equal (cdr (car commands))
                               '("--state-dir" "/tmp/goblins-test" "terminal" "attach"
                                 "session-a" "t1" "--snapshot" "--size" "40x120")))
                (with-current-buffer buffer
                  (should (equal (alist-get 'terminal ghostel-identity) "t1"))
                  (cl-letf (((symbol-function 'ghostel-set-size) #'ignore))
                    (goblins--bridge-filter goblins--bridge "\0\0\0\0"))
                  (funcall (plist-get made :resize) '(100 . 30)))
                (should (equal requests '((terminals.resize (:session "session-a" :terminal "t1"
                                                             :rows 30 :cols 100)))))
                ;; The live bridge is this Emacs's buffer for the terminal.
                (should (eq (goblins--session-terminal-buffer source "session-a" "t1") buffer)))
            (delete-process (goblins--terminal-process buffer))
            (kill-buffer buffer)))))))

(ert-deftest goblins-disconnect-closes-the-connection-without-waiting ()
  (let (warnings)
    (with-temp-buffer
      ;; A connection is a relay process that stays until its input ends.
      (setq goblins--connection
            (make-instance 'jsonrpc-process-connection
                           :name "goblins-test"
                           :process (make-process :name "goblins" :command '("cat")
                                                  :connection-type 'pipe :noquery t)))
      (let ((process (jsonrpc--process goblins--connection))
            (start (float-time)))
        (cl-letf (((symbol-function 'jsonrpc--warn)
                   (lambda (&rest args) (push args warnings))))
          (goblins--disconnect))
        (should-not warnings)
        (should-not (process-live-p process))
        (should (< (- (float-time) start) 0.3))
        (should-not goblins--connection)))))

(defun goblins-test--lost-connection (script)
  "The loss notice of a connection whose client ran the shell SCRIPT and ended."
  (let* ((name (make-temp-name "goblins-test-loss-"))
         (connection
          (make-instance
           'jsonrpc-process-connection :name name
           :process (lambda ()
                      (goblins--client-process name (list "sh" "-c" script))))))
    (unwind-protect
        (progn
          ;; Wait on the client alone, so what it wrote to standard error is
          ;; still unread, as when its sentinel runs first.
          (let ((process (jsonrpc--process connection))
                (deadline (+ (float-time) 10)))
            (while (and (process-live-p process) (< (float-time) deadline))
              (accept-process-output process 0.02 nil t))
            (should-not (process-live-p process)))
          (goblins--loss-notice connection))
      (jsonrpc-shutdown connection t))))

(ert-deftest goblins-a-lost-connection-reports-what-the-client-said ()
  (goblins-test--buffer
    (setq goblins--subscription nil)
    ;; Never subscribed: the client's first message, without its own name.
    (should (equal (goblins-test--lost-connection
                    "printf '\\ngoblins: start the server first\\nmore\\n' >&2")
                   "Cannot connect: start the server first"))
    (should (equal (goblins-test--lost-connection "echo 'ssh: no route' >&2; exit 255")
                   "Cannot connect: ssh: no route"))
    ;; A silent end, and the end of a connection that had subscribed.
    (should (equal (goblins-test--lost-connection "exit 0") "Disconnected"))
    (setq goblins--subscription "sub")
    (should (equal (goblins-test--lost-connection "echo 'goblins: late' >&2")
                   "Disconnected"))))

(ert-deftest goblins-pins-belong-to-one-goblin ()
  (let ((goblins--pins (make-hash-table :test #'equal)))
    (should (equal (goblins-pin-host "g" "/s" "i" "i-s1") "g"))
    (should (equal (goblins-pin-host "g" "/s" "i" "i-s1") "g"))
    (should-error (goblins-pin-host "g" "/other" "j" "j-s1"))
    (should-error (goblins-pin-host "g" "/s" "i" nil))
    (should (equal (goblins--pin-or-id "g" "/s" "i" "i-s2") "i-s2"))
    ;; A stopped goblin's pins are released from its daemon's snapshot.
    (with-temp-buffer
      (setq goblins--directory "/s" goblins--instance "i"
            goblins--snapshot (list :sessions (vector (list :id "i-s1" :state "stopped")
                                                      (list :id "i-s2" :state "running"))))
      (cl-letf (((symbol-function 'goblins-tramp-release)
                 (lambda (host _) (remhash host goblins--pins))))
        (goblins--release-stopped-pins)))
    (should-not (goblins-pin "g"))
    (should (goblins-pin "i-s2"))))

(ert-deftest goblins-tramp-keeps-stale-pins-through-failures-and-configuration-changes ()
  "A failed exec or a changed default daemon never resolves a namesake afresh."
  (let* ((goblins--pins (make-hash-table :test #'equal))
         (goblins-state-directory "/other-daemon")
         (vec (tramp-dissect-file-name "/goblins:gribble:/tmp/"))
         (tramp-current-connection (list vec))
         (default-directory "/goblins:gribble:/tmp/")
         calls)
    (puthash "gribble" '("/original" "old-instance" "old-session") goblins--pins)
    (cl-letf (((symbol-function 'goblins-tramp--resolve)
               (lambda (&rest _) (ert-fail "Rebound a stale pin")))
              ((symbol-function 'goblins-tramp--process-environment) (lambda (_) nil))
              ((symbol-function 'goblins-tramp--program) (lambda () "/cli"))
              ((symbol-function 'call-process)
               (lambda (&rest args) (push args calls) 255)))
      (dotimes (_ 2)
        (should (= 255 (goblins-tramp--process-file #'ignore "sh" nil nil nil "-c" "echo refused")))
        (should (equal (goblins-tramp--pin vec) '("/original" "old-instance" "old-session")))
        (should (equal (mapcar #'goblins-tramp--pin-field '(0 1 2))
                       '("/original" "old-instance" "old-session"))))
      (should (equal calls
                     (make-list 2 '("/cli" nil nil nil "--state-dir" "/original" "exec"
                                    "--instance" "old-instance" "--session" "old-session"
                                    "--workdir" "/tmp/" "gribble" "--" "sh" "-c" "echo refused")))))))

(ert-deftest goblins-tramp-process-file-preserves-redirections-status-and-ownership ()
  (let* ((goblins--pins (make-hash-table :test #'equal))
         (default-directory "/goblins:gribble:/tmp/") calls fallback)
    (puthash "gribble" '("/state" "instance" "session") goblins--pins)
    (cl-letf (((symbol-function 'goblins-tramp--process-environment)
               (lambda (_) '("FROM_EMACS=literal value")))
              ((symbol-function 'goblins-tramp--program) (lambda () "/cli"))
              ((symbol-function 'goblins-tramp--busy-p) (lambda (_) t))
              ((symbol-function 'call-process)
               (lambda (&rest args)
                 (should (equal default-directory temporary-file-directory))
                 (push args calls) 3)))
      (should (= 3 (goblins-tramp--sh-process-file
                    #'ignore "sh" nil t nil "-c" "echo value")))
      (should (equal (car calls)
                     '("/cli" nil t nil "--state-dir" "/state" "exec" "--instance" "instance"
                       "--session" "session" "--workdir" "/tmp/" "--env" "FROM_EMACS=literal value"
                       "gribble" "--" "sh" "-c" "echo value")))
      (should (= 3 (goblins-tramp--process-file
                    #'ignore "cat" "/goblins:gribble:/tmp/in with spaces"
                    '(t "/goblins:gribble:/tmp/err with spaces") nil "literal argument")))
      (let ((args (car calls)))
        (should (equal (seq-take args 4) '("/cli" nil (t nil) nil)))
        (should (equal (cdr (member "--" args))
                       '("/bin/sh" "-c"
                         "in=$1 err=$2; shift 2; if [ -n \"$in\" ]; then exec <\"$in\"; fi; if [ -n \"$err\" ]; then exec 2>\"$err\"; fi; exec \"$@\""
                         "sh" "/tmp/in with spaces" "/tmp/err with spaces" "cat" "literal argument"))))
      ;; Files on a different host remain TRAMP's responsibility.
      (setq calls nil)
      (should (= 7 (goblins-tramp--process-file
                    (lambda (&rest args) (setq fallback args) 7)
                    "cat" "/ssh:elsewhere:/input" t nil "arg")))
      (should (equal fallback '("cat" "/ssh:elsewhere:/input" t nil "arg")))
      (should-not calls))))

(ert-deftest goblins-tramp-transfers-and-async-commands-use-local-pipes ()
  (let ((vec (tramp-dissect-file-name "/goblins:gribble:/")) called)
    (should-not (goblins-tramp--inline-compress
                 (lambda (&rest _) (setq called t)) vec))
    (should-not called)
    (should (eq 'native (goblins-tramp--inline-compress
                         (lambda (&rest args) (setq called args) 'native)
                         (tramp-dissect-file-name "/ssh:other:/") 'argument)))
    (should (equal (cdr called) '(argument))))
  (let ((method (cdr (assoc "goblins" tramp-methods))))
    (should (equal (cadr (assq 'tramp-direct-async method)) '("/bin/sh" "-c")))
    (should (member '("--tty=auto") (cadr (assq 'tramp-login-args method))))
    (should (member '("--instance" "%I") (cadr (assq 'tramp-login-args method))))
    (should (member '("--session" "%S") (cadr (assq 'tramp-login-args method))))))

(ert-deftest goblins-tramp-release-closes-files-before-unpinning-and-keeps-terminal-output ()
  (let* ((goblins--pins (make-hash-table :test #'equal))
         (notes (generate-new-buffer "goblins-release-notes"))
         (shell (generate-new-buffer "goblins-release-terminal"))
         cleaned)
    (puthash "gribble" '("/state" "instance" "session") goblins--pins)
    (unwind-protect
        (cl-letf (((symbol-function 'tramp-cleanup-connection)
                   (lambda (&rest _)
                     (should-not (buffer-live-p notes))
                     (should-not (goblins-pin "gribble"))
                     (setq cleaned t))))
          (with-current-buffer notes
            (setq default-directory "/goblins:gribble:/tmp/")
            (insert "unsaved sandbox notes"))
          (with-current-buffer shell
            (setq-local default-directory "/goblins:gribble:/"
                        ghostel-identity '((kind . goblins-shell)))
            (insert "terminal output"))
          (goblins-tramp-release "gribble" "different-session")
          (should (buffer-live-p notes))
          (should (goblins-pin "gribble"))
          (should-not cleaned)
          (goblins-tramp-release "gribble" "session")
          (should cleaned)
          (should (buffer-live-p shell))
          (with-current-buffer shell
            (should (equal default-directory (expand-file-name "~/")))
            (should (equal (buffer-string) "terminal output"))))
      (dolist (buffer (list notes shell))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest goblins-tramp-completion-lists-only-running-goblins ()
  (cl-letf (((symbol-function 'goblins-tramp--state-directory) (lambda () "/state"))
            ((symbol-function 'goblins-tramp--sessions)
             (lambda (directory)
               (should (equal directory "/state"))
               '("instance" (:id "old" :agent_name "gone" :state "stopped")
                            (:id "live" :agent_name "gribble" :state "running")))))
    (should (equal (goblins-tramp--completion-function "goblins") '((nil "gribble"))))
    (let ((non-essential t))
      (should (equal (tramp-completion-handle-file-name-all-completions "goblins:gr" "/")
                     '("goblins:gribble:"))))))

(defun goblins-test--host-pids (marker)
  "PIDs of host processes whose command line contains MARKER."
  (cl-remove-if-not
   (lambda (pid)
     (ignore-errors
       (with-temp-buffer
         (insert-file-contents-literally (format "/proc/%s/cmdline" pid))
         (search-forward marker nil t))))
   (directory-files "/proc" nil "\\`[0-9]+\\'")))

(defun goblins-test--in (directory goblin script)
  "Run SCRIPT in GOBLIN of DIRECTORY's daemon with the CLI; return its output."
  (with-temp-buffer
    (let ((default-directory temporary-file-directory))
      (call-process goblins-executable nil '(t nil) nil "--state-dir" directory
                    "exec" goblin "--" "sh" "-c" script))
    (buffer-string)))

(defun goblins-test--start-goblin (source name)
  "Start goblin NAME in SOURCE's daemon and return its session ID once running."
  (let (id)
    (goblins-test--wait
     (lambda ()
       (setq id (or id (ignore-errors
                         (plist-get (goblins--host-call
                                     source 'sessions.start
                                     (list :key (format "%s-%s" name (random 100000000))
                                           :name "plain" :agent_name name
                                           :configuration (getenv "GOBLINS_TEST_MANIFEST")
                                           :rows 24 :cols 80 :detached t))
                                    :session))))
       (and id (equal (plist-get (goblins--snapshot-session
                                  (buffer-local-value 'goblins--snapshot source) id)
                                 :state)
                      "running")))
     90)
    id))

(defun goblins-test--stop-goblin (source id)
  (goblins--host-call source 'sessions.stop (list :session id))
  (goblins-test--wait
   (lambda () (equal (plist-get (goblins--snapshot-session
                                 (buffer-local-value 'goblins--snapshot source) id)
                                :state)
                     "stopped"))))

(defun goblins-test--pin (host)
  (goblins-pin host))

(defun goblins-test--type-until (input regexp)
  "Type INPUT into this terminal once a second until its text matches REGEXP.
A client behind the slow fake ssh starts seconds after its process does, and
drops what was typed before it took over the terminal."
  (let ((deadline (+ (float-time) 30)))
    (while (and (not (string-match-p regexp (buffer-string))) (< (float-time) deadline))
      (ghostel-send-string input)
      (accept-process-output nil 1))
    (unless (string-match-p regexp (buffer-string))
      (ert-fail (list 'buffer 'lacks regexp (buffer-name) (buffer-string))))))

(defun goblins-test--tramp-scenario ()
  (let* ((directory (getenv "GOBLINS_TEST_STATE"))
         (other (getenv "GOBLINS_TEST_OTHER_STATE"))
         (goblins-state-directory directory)
         (goblins-executable (getenv "GOBLINS_APP"))
         (ghostel-query-before-killing nil)
         (source (goblins--connect))
         (first (goblins-test--start-goblin source "gribble"))
         (file "/goblins:gribble:/tmp/notes.txt")
         (tmp "/goblins:gribble:/tmp/")
         notes ghostel-used)
    (ert-info ("visit and save files, then use eshell and dired")
      ;; Visit, save and list files; the connection is pinned to the session.
      (setq notes (find-file file))
      (insert "hello from emacs\n")
      (save-buffer)
      (should (equal (goblins-test--in directory "gribble" "cat /tmp/notes.txt")
                     "hello from emacs\n"))
      (should (equal (nth 2 (goblins-test--pin "gribble")) first))
      (with-current-buffer (dired tmp)
        (goto-char (point-min))
        (should (search-forward "notes.txt" nil t)))
      ;; Eshell runs external commands inside the sandbox.
      (require 'eshell)
      (let ((default-directory tmp))
        (should (equal (string-trim (eshell-command-result "id -u")) "1000"))
        (should (equal (string-trim (eshell-command-result "cat notes.txt")) "hello from emacs")))
      ;; goblins-eshell and goblins-dired open in the goblin's directory.
      (let ((session (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source) first)))
        (with-current-buffer (goblins-eshell session #'ignore source)
          (should (equal default-directory "/goblins:gribble:/workspace/"))
          (goto-char (point-max))
          (insert "cat /tmp/notes.txt")
          (eshell-send-input)
          (goblins-test--wait (lambda () (string-match-p "^hello from emacs$" (buffer-string)))))
        (with-current-buffer (goblins-dired session #'ignore source)
          (should (derived-mode-p 'dired-mode))
          (should (equal default-directory "/goblins:gribble:/workspace/")))))
    (ert-info ("cancel a compilation inside the goblin")
      ;; Cancelling a compilation leaves no remote process behind.
      (let ((default-directory tmp)
            (compilation-ask-about-save nil))
        (with-current-buffer (compile "sleep 4242421; echo finished")
          (goblins-test--wait (lambda () (goblins-test--host-pids "sleep\0004242421")))
          (kill-compilation)
          (goblins-test--wait (lambda () (null (goblins-test--host-pids "sleep\0004242421")))))))
    (ert-info ("refuse an editor request, then approve and finish files")
      ;; goblins-editor asks first: the popup names the goblin and its files,
      ;; and nothing opens until you approve.  A refusal fails the editor.
      (let ((editor (start-process "refused-editor" (generate-new-buffer " *refused*")
                                   goblins-executable "--state-dir" directory "exec" "gribble"
                                   "--" "goblins-editor" "/tmp/r1")))
        (goblins-test--wait (lambda () goblins--pending-edits))
        (should (get-buffer-window goblins--popup-buffer-name))
        (with-current-buffer goblins--popup-buffer-name
          (should (string-match-p "gribble wants to open in Emacs\n +/tmp/r1" (buffer-string)))
          (goblins-request-popup-deny))
        ;; The process can be reported as exited before Emacs has read its
        ;; last output, so wait for the message as well as the exit.
        (goblins-test--wait
         (lambda () (and (not (process-live-p editor))
                         (string-match-p "refused" (with-current-buffer (process-buffer editor)
                                                     (buffer-string))))))
        (should-not (eq (process-exit-status editor) 0))
        (should-not (get-file-buffer "/goblins:gribble:/tmp/r1"))
        (should-not (get-buffer-window goblins--popup-buffer-name)))
      ;; goblins-editor blocks until every file is done with C-x #.
      (let* ((editor (start-process "goblins-editor" (generate-new-buffer " *editor*")
                                    goblins-executable "--state-dir" directory "exec" "gribble"
                                    "--" "goblins-editor" "+2" "/tmp/m1" "/tmp/m2"))
             (m1 "/goblins:gribble:/tmp/m1") (m2 "/goblins:gribble:/tmp/m2"))
        (goblins-test--wait (lambda () goblins--pending-edits))
        (should-not (get-file-buffer m1))
        (with-current-buffer goblins--popup-buffer-name
          (should (string-match-p "/tmp/m1:2\n +/tmp/m2" (buffer-string)))
          (goblins-request-popup-accept))
        (goblins-test--wait (lambda () (and (get-file-buffer m1) (get-file-buffer m2))))
        (dolist (name (list m1 m2))
          (with-current-buffer (get-file-buffer name)
            (insert (file-name-nondirectory name))
            (save-buffer)
            (should (process-live-p editor))
            (server-edit)))
        (goblins-test--wait (lambda () (not (process-live-p editor))))
        (should (eq (process-exit-status editor) 0))
        (should (equal (goblins-test--in directory "gribble" "cat /tmp/m1 /tmp/m2") "m1m2"))))
    (ert-info ("use a shell, paste an image, detach and reattach")
      ;; A shell inside the goblin, alongside its agent terminal.
      (when (and (require 'ghostel nil t) (require 'ghostel-module nil t))
        (let ((shell (goblins-shell (goblins--snapshot-session
                                     (buffer-local-value 'goblins--snapshot source) first))))
          (with-current-buffer shell
            (should (equal default-directory "/goblins:gribble:/"))
            (goblins-test--wait (lambda () (process-live-p ghostel--process)))
            (ghostel-send-string "echo SHELL-$((6*7))\n")
            (goblins-test--wait (lambda () (string-match-p "SHELL-42" (buffer-string))))
            ;; A pasted image lands byte for byte in the goblin's /tmp, its
            ;; path pasted after the command.
            (let ((image (apply #'concat (make-list 256 (apply #'unibyte-string
                                                               (number-sequence 0 255))))))
              (ghostel-send-string "echo PASTED:")
              (goblins--yank-media-image 'image/png image)
              (ghostel-send-string "\n")
              (goblins-test--wait
               (lambda () (string-match-p "^PASTED:/tmp/goblins-clipboard/[0-9-]+\\.png$"
                                          (buffer-string))))
              (should (equal (goblins-test--in directory "gribble"
                                               "cat /tmp/goblins-clipboard/*.png | sha256sum")
                             (format "%s  -\n" (secure-hash 'sha256 image))))))
          ;; The shell is a terminal of the goblin: the snapshot lists it and
          ;; the sidebar shows it under its goblin; it counts as no shell.
          (require 'goblins-workspace)
          (let ((record (lambda ()
                          (goblins--snapshot-session (buffer-local-value 'goblins--snapshot source)
                                                     first)))
                (attached (lambda (id)
                            (eq (plist-get (goblins--session-terminal
                                            (goblins--snapshot-session
                                             (buffer-local-value 'goblins--snapshot source) first)
                                            id)
                                           :attached)
                                t))))
            (goblins-test--wait (lambda () (funcall attached "t1")))
            (should (equal (plist-get (goblins--session-terminal (funcall record) "t1") :origin)
                           "host"))
            (should (zerop (or (plist-get (funcall record) :shells) 0)))
            (should (string-match-p "› shell\n" (goblins--sidebar-text source nil)))
            (should (eq (goblins--session-terminal-buffer source first "t1") shell))
            ;; Killing the buffer detaches the terminal, which keeps running
            ;; with its screen; attaching it again brings the screen back.
            (kill-buffer shell)
            (goblins-test--wait (lambda () (not (funcall attached "t1"))))
            (should (goblins--session-terminal (funcall record) "t1"))
            (setq shell (goblins-terminal-attach "t1" (funcall record) #'pop-to-buffer source))
            (with-current-buffer shell
              (goblins-test--wait-text "SHELL-42")
              (should (string-match-p "PASTED:/tmp/goblins-clipboard/" (buffer-string)))
              (ghostel-send-string "echo AGAIN-$((6*7))\n")
              (goblins-test--wait-text "AGAIN-42"))
            ;; With `goblins-terminal-snapshot' the buffer is a bridged
            ;; terminal: it restores the terminal from its snapshot, then
            ;; follows its output and types into it.
            (kill-buffer shell)
            (goblins-test--wait (lambda () (not (funcall attached "t1"))))
            (let ((goblins-terminal-snapshot t))
              (setq shell (goblins-terminal-attach "t1" (funcall record) #'pop-to-buffer source)))
            (with-current-buffer shell
              (should-not ghostel--process)
              (should (process-live-p (goblins--terminal-process)))
              (goblins-test--wait-text "AGAIN-42")
              (ghostel-send-string "echo SNAP-$((6*7))\n")
              (goblins-test--wait-text "SNAP-42"))
            (goblins-test--wait (lambda () (funcall attached "t1")))
            ;; A smaller window resizes the terminal through the daemon.
            (let* ((rows (cdr (with-current-buffer shell (ghostel-terminal-size))))
                   (below (with-selected-window (get-buffer-window shell)
                            (split-window-below))))
              (redisplay t)
              (goblins-test--wait
               (lambda ()
                 (let ((size (with-current-buffer shell (ghostel-terminal-size))))
                   (and (< (cdr size) rows)
                        (eql (plist-get (goblins--session-terminal (funcall record) "t1") :rows)
                             (cdr size))))))
              (delete-window below))
            ;; A Ghostel that cannot restore the snapshot falls back to a
            ;; redraw in the same buffer, once the daemon has detached.
            (kill-buffer shell)
            (goblins-test--wait (lambda () (not (funcall attached "t1"))))
            (let ((goblins-terminal-snapshot t))
              (cl-letf (((symbol-function 'ghostel-restore-snapshot)
                         (lambda (_) (error "UnsupportedVersion"))))
                (setq shell (goblins-terminal-attach "t1" (funcall record) #'pop-to-buffer
                                                     source))
                (with-current-buffer shell
                  (goblins-test--wait (lambda () (process-live-p ghostel--process)))
                  (should-not goblins--bridge)
                  (should (equal default-directory "/goblins:gribble:/"))
                  (goblins-test--wait-text "SNAP-42"))))
            (goblins-test--wait (lambda () (funcall attached "t1")))
            (should (eq (goblins--session-terminal-buffer source first "t1") shell))
            ;; A full-screen program is redrawn on the alternate screen.
            (let ((full (goblins-terminal
                         '("sh" "-c"
                           "printf '\\033[?1049h\\033[2J\\033[3;5HFULLSCREEN'; exec sleep 600")
                         "full" (funcall record) #'pop-to-buffer source)))
              (with-current-buffer full
                (goblins-test--wait-text "FULLSCREEN"))
              (kill-buffer full)
              (goblins-test--wait (lambda () (not (funcall attached "t2"))))
              (let ((again (goblins-terminal-attach "t2" (funcall record) #'pop-to-buffer source)))
                (with-current-buffer again
                  (goblins-test--wait-text "FULLSCREEN"))
                ;; And restored from its snapshot, alternate screen and all.
                (kill-buffer again)
                (goblins-test--wait (lambda () (not (funcall attached "t2"))))
                (let ((goblins-terminal-snapshot t))
                  (setq again (goblins-terminal-attach "t2" (funcall record) #'pop-to-buffer
                                                       source)))
                (with-current-buffer again
                  (goblins-test--wait-text "FULLSCREEN")))
              ;; Closing it takes it out of the snapshot.
              (goblins--host-call source 'terminals.close (list :session first :terminal "t2"))
              (goblins-test--wait (lambda () (not (goblins--session-terminal (funcall record) "t2"))))))
          (setq ghostel-used t))))
    (ert-info ("stop releases its files and pins; another server keeps its own identity")
      ;; Stopping the goblin kills its buffers before the pin is released, so
      ;; a later goblin with the same name is pinned afresh.
      (goblins-test--stop-goblin source first)
      (goblins-test--wait (lambda () (not (buffer-live-p notes))))
      (should-not (goblins-test--pin "gribble"))
      (should-not (cl-some (lambda (b) (goblins-tramp--buffer-vec b))
                           (cl-remove-if #'goblins-tramp--terminal-p (buffer-list))))
      (goblins-test--start-goblin source "gribble")
      ;; Pointing goblins.el at another daemon does not move existing connections.
      (goblins-test--in directory "gribble" "echo first-daemon > /tmp/which")
      (goblins-test--in other "gribble" "echo other-daemon > /tmp/which")
      (with-current-buffer (find-file-noselect "/goblins:gribble:/tmp/which")
        (let ((goblins-state-directory other))
          (revert-buffer t t)
          (should (equal (buffer-string) "first-daemon\n"))))
      ;; An edit from the other daemon's namesake never opens this daemon's
      ;; file: refused while the name is pinned here, its own once released.
      (let* ((goblins-editor-approval 'approve)
             (edit (lambda ()
                    (let ((process (start-process "other-editor" (generate-new-buffer " *other*")
                                                  goblins-executable "--state-dir" other "exec"
                                                  "gribble" "--" "goblins-editor" "--no-wait"
                                                  "/tmp/which")))
                      (goblins-test--wait (lambda () (not (process-live-p process))))
                      (process-exit-status process)))))
        (should-not (eq (funcall edit) 0))
        (goblins-tramp-release "gribble")
        (should-not (get-file-buffer "/goblins:gribble:/tmp/which"))
        (should (eq (funcall edit) 0))
        (should (equal (car (goblins-test--pin "gribble")) other))
        (with-current-buffer (get-file-buffer "/goblins:gribble:/tmp/which")
          (should (equal (buffer-string) "other-daemon\n")))
        (goblins-tramp-release "gribble")))
    (ert-info ("a daemon on another machine connects through its endpoint")
      ;; tests/fake-ssh stands in for ssh and takes four seconds to connect,
      ;; longer than a local daemon is given.  The other daemon runs here, so
      ;; its files need no prefix.
      (let* ((goblins-endpoints `(("other" :host "fake" :state-dir ,other
                                   :program ,goblins-executable)))
             (goblins--file-prefix-override "")
             (key (concat "/ssh:fake:" other))
             (started (float-time))
             ;; Only the connection tests the longer remote deadline. Don't
             ;; make every subsequent file and terminal operation sleep.
             (remote (let ((process-environment (copy-sequence process-environment)))
                       (setenv "GOBLINS_FAKE_SSH_DELAY" "4")
                       (goblins--connect (goblins--endpoint-key (car goblins-endpoints))))))
        (should (>= (- (float-time) started) 4))
        (with-current-buffer remote
          (should (equal goblins--directory key))
          (should (equal (buffer-name) (format "*Goblins: %s*" key)))
          (should (cl-some (lambda (session)
                             (and (equal (plist-get session :agent_name) "gribble")
                                  (equal (plist-get session :state) "running")))
                           (append (plist-get goblins--snapshot :sessions) nil))))
        ;; It is another daemon than the first one.
        (should-not (equal (buffer-local-value 'goblins--instance remote)
                           (buffer-local-value 'goblins--instance source)))
        ;; The first daemon's sidebar lists this one's goblin under its heading.
        (require 'goblins-workspace)
        (let ((text (substring-no-properties (goblins--sidebar-text source nil))))
          (should (string-match "^▾ ⇄ other$" text))
          (should (string-match-p "gribble" (substring text (match-end 0))))
          (should (string-match-p "gribble" (substring text 0 (match-beginning 0)))))
        (let* ((work (file-name-as-directory (getenv "GOBLINS_TEST_OTHER_WORK")))
               (session (cl-find "gribble"
                                 (append (plist-get (buffer-local-value 'goblins--snapshot remote)
                                                    :sessions)
                                         nil)
                                 :key (lambda (s) (plist-get s :agent_name)) :test #'equal))
               (id (plist-get session :id))
               ;; Pinned to the daemon there, as the commands below pin it.
               (host (goblins-tramp--session-host remote session))
               (tmp (format "/goblins:%s:/tmp/" host)))
          (should (equal host "gribble"))
          (should (equal (goblins-test--pin "gribble")
                         (list key (buffer-local-value 'goblins--instance remote) id)))
          ;; Its files are written and its commands run through the CLI.
          (write-region "from afar\n" nil (concat tmp "afar.txt"))
          (should (equal (let ((default-directory tmp))
                           (with-temp-buffer
                             (process-file "cat" nil t nil "afar.txt")
                             (buffer-string)))
                         "from afar\n"))
          (should (equal (goblins-test--in other "gribble" "cat /tmp/afar.txt") "from afar\n"))
          (when ghostel-used
            ;; The agent's terminal, in the goblin's directory on that machine.
            (let ((terminal (goblins--attach remote id #'pop-to-buffer)))
              (with-current-buffer terminal
                (should (equal default-directory work))
                (should (equal goblins--directory key))
                (goblins-test--type-until "echo AFAR-$((6*7))\n" "AFAR-42"))
              (kill-buffer terminal))
            ;; A shell inside it.
            (let ((shell (goblins-shell session #'pop-to-buffer remote)))
              (with-current-buffer shell
                (should (equal default-directory "/goblins:gribble:/"))
                (goblins-test--type-until "cat /tmp/afar.txt | tr a-z A-Z\n" "FROM AFAR"))
              (kill-buffer shell))
            ;; A new goblin there, with that machine's configurations.
            (let* ((configs (goblins--configurations key))
                   (terminal (goblins--launch key "plain" (plist-get configs :configuration)
                                              (directory-file-name work) nil #'pop-to-buffer))
                   (launched (nth 2 (buffer-local-value 'goblins--session-key terminal))))
              (should (member "plain" (plist-get configs :names)))
              (should (equal (buffer-local-value 'default-directory terminal) work))
              (goblins-test--wait
               (lambda ()
                 (let ((record (goblins--snapshot-session
                                (buffer-local-value 'goblins--snapshot remote) launched)))
                   (and (equal (plist-get record :state) "running")
                        (equal (plist-get record :cwd) (directory-file-name work))))))
              ;; Killing it closes its buffer.
              (goblins-test--stop-goblin remote launched)
              (goblins-test--wait (lambda () (not (buffer-live-p terminal))))))
          (goblins-tramp-release host))
        (kill-buffer remote)))
    (if ghostel-used "ok ghostel" "ok")))

(defvar goblins-test--backtrace nil)

(ert-deftest goblins-attach-says-that-its-terminal-is-new ()
  (let ((goblins-terminal-snapshot nil) marker)
    (cl-letf (((symbol-function 'ghostel-exec)
               (lambda (&rest _) (setq marker (getenv "GOBLINS_NEW_TERMINAL")))))
      (goblins--run-attach nil "goblins" '("attach" "a") nil nil nil nil)
      (should (equal marker "1"))
      (setq marker nil)
      (with-temp-buffer
        (goblins--bridge-redraw (current-buffer) "goblins" '("attach" "a") nil))
      (should (equal marker "1")))))

(defun goblins-test-box-live ()
  "Files, a process and an edit in the goblin boxed, which runs in a box."
  (let* ((directory (getenv "GOBLINS_TEST_STATE"))
         (goblins-state-directory directory)
         (goblins-executable (getenv "GOBLINS_APP"))
         (goblins-editor-approval 'approve)
         (project (concat "/goblins:boxed:" (getenv "GOBLINS_TEST_PROJECT") "/"))
         (default-directory temporary-file-directory))
    (setq server-name "goblins-test"
          server-socket-dir (getenv "GOBLINS_TEST_SERVER_DIR"))
    (server-start)
    ;; A file shared with the host, and a new one on the box's own disk.
    (with-current-buffer (find-file-noselect (concat project "notes.txt"))
      (should (equal (buffer-string) "from the host\n"))
      (goto-char (point-max))
      (insert "from Emacs\n")
      (save-buffer))
    (with-current-buffer (find-file-noselect "/goblins:boxed:~/new.txt")
      (insert "héllo from Emacs\n")
      (save-buffer))
    (should (equal (goblins-test--in directory "boxed" "cat ~/new.txt") "héllo from Emacs\n"))
    (with-current-buffer (dired-noselect project)
      (goto-char (point-min))
      (should (search-forward "notes.txt" nil t)))
    ;; A process there, which ends with Emacs' own.
    (let* ((default-directory project)
           (running (lambda ()
                      (string-match-p "sleep 6001" (goblins-test--in
                                                    directory "boxed"
                                                    "cat /proc/[0-9]*/cmdline | tr '\\0' ' '"))))
           (process (start-file-process "boxed-sleep" nil "sleep" "6001")))
      (goblins-test--wait running)
      (delete-process process)
      (goblins-test--wait (lambda () (not (funcall running)))))
    ;; $EDITOR in the box waits until the file is done here.
    (let ((editor (start-process "boxed-editor" nil goblins-executable "--state-dir" directory
                                 "exec" "boxed" "--" "sh" "-c" "$EDITOR /tmp/message"))
          (message "/goblins:boxed:/tmp/message"))
      (goblins-test--wait (lambda () (get-file-buffer message)))
      (with-current-buffer (get-file-buffer message)
        (insert "edited\n")
        (save-buffer)
        (should (process-live-p editor))
        (server-edit))
      (goblins-test--wait (lambda () (not (process-live-p editor))))
      (should (eq (process-exit-status editor) 0))
      (should (equal (goblins-test--in directory "boxed" "cat /tmp/message") "edited\n")))))

(defun goblins-test-tramp-live ()
  "Run the TRAMP scenario, write ok or the failure to the result file, exit."
  (let ((result (getenv "GOBLINS_TEST_RESULT")))
    (condition-case err
        (progn
          (setq server-name (getenv "GOBLINS_TEST_SERVER_NAME")
                server-socket-dir (getenv "GOBLINS_TEST_SERVER_DIR"))
          (server-start)
          (write-region (handler-bind ((error (lambda (_) (setq goblins-test--backtrace
                                                                (backtrace-to-string)))))
                          (goblins-test--tramp-scenario))
                        nil result))
      (error (write-region (format "%S\n%s\n%s" err goblins-test--backtrace
                                   (with-current-buffer (messages-buffer)
                                     (buffer-substring (max (point-min) (- (point-max) 3000))
                                                       (point-max))))
                           nil result)))
    (kill-emacs 0)))

;;; goblins-tests.el ends here

(ert-deftest goblins-activity-is-visible-with-old-snapshot-fallback ()
  (with-temp-buffer
    (goblins--insert-agent-fields (list :id "a" :state "running" :name "shell"))
    (should (string-match-p "Activity:.*unknown" (buffer-string))))
  (with-temp-buffer
    (goblins--insert-agent-fields (list :id "a" :state "running" :name "shell"
                                       :agent_state "waiting-input"))
    (should (string-match-p "Activity:.*waiting-input" (buffer-string)))))

(ert-deftest goblins-unknown-activity-shows-why ()
  (let* ((problem '(:code "mod-not-loaded" :message "The Goblins mod is not loaded"))
         (silent (goblins-test--session "silent" :cwd "/p" :agent_state "unknown"
                                        :activity_problem problem))
         (warning "⚠ activity unknown: The Goblins mod is not loaded (mod-not-loaded)"))
    (should (equal (goblins--activity-problem silent) warning))
    (should-not (goblins--activity-problem
                 (goblins-test--session "quiet" :agent_state "unknown" :activity_problem nil)))
    ;; Details in the status buffer.
    (with-temp-buffer
      (goblins--insert-agent-fields silent)
      (should (string-match-p (concat "Activity:.*unknown\n *" (regexp-quote warning))
                              (buffer-string))))
    ;; The goblin's info page.
    (goblins-test--view nil
      (with-current-buffer source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vconcat (mapcar (lambda (s)
                                            (if (equal (plist-get s :id) "session-a")
                                                (append (list :activity_problem problem) s)
                                              s))
                                          (plist-get goblins--snapshot :sessions))))))
      (with-current-buffer (goblins--info-buffer source "session-a")
        (should (string-match-p (regexp-quote warning) (buffer-string)))))
    ;; The dashboard row.
    (should (equal (goblins--activity silent) '("unknown" "⚠" goblins-status-input)))
    ;; The sidebar, unfolded and folded.
    (goblins-test--sidebar (list silent)
      (setq goblins--sidebar-view 'all)
      (goblins--sidebar-render)
      (should (string-match-p (regexp-quote warning) (goblins-test--sidebar-plain)))
      (should (equal (substring-no-properties (goblins--sidebar-activity silent)) "⚠"))
      (should (equal (get-text-property 0 'help-echo (goblins--sidebar-activity silent))
                     warning)))))

(ert-deftest goblins-activity-functions-run-on-every-change ()
  (goblins-test--buffer
    (let (changes approvals
          (snapshot (lambda (&rest states)
                      (list :permissions []
                            :sessions (vconcat
                                       (cl-loop for (id state) on states by #'cddr
                                                collect (goblins-test--session id :agent_state state)))))))
      (let ((goblins-activity-functions
             (list (lambda (session new old)
                     (push (list (plist-get session :id) new old) changes))))
            (goblins-approval-hook (list (lambda (s) (push (plist-get s :id) approvals)))))
        ;; Activity already shown when Emacs connects is not reported.
        (setq goblins--seen-activity 'unset goblins--seen-approvals 'unset
              goblins--snapshot (funcall snapshot "a" "idle"))
        (goblins--note-requests)
        (should-not changes)
        ;; A change, and a goblin the last snapshot did not hold.
        (setq goblins--snapshot (funcall snapshot "a" "working" "b" "unknown"))
        (goblins--note-requests)
        (should (equal (reverse changes) '(("a" "working" "idle") ("b" "unknown" nil))))
        ;; An unchanged snapshot reports nothing.
        (setq changes nil)
        (goblins--note-requests)
        (should-not changes)
        ;; The approval hook still runs, after the activity functions.
        (setq goblins--snapshot (funcall snapshot "a" "waiting-approval" "b" "unknown"))
        (goblins--note-requests)
        (should (equal changes '(("a" "waiting-approval" "working"))))
        (should (equal approvals '("a")))
        ;; A failing function does not stop the approval hook.
        (setq changes nil approvals nil)
        (let ((goblins-activity-functions
               (cons (lambda (&rest _) (error "Broken")) goblins-activity-functions)))
          (setq goblins--snapshot (funcall snapshot "a" "working" "b" "waiting-approval"))
          (goblins--note-requests))
        (should (equal approvals '("b")))))))

;;; Messages

(require 'goblins-messages)

(defun goblins-test--message (id sender recipient body conversation created &optional reply-to)
  (list :id id :sender sender :sender_name (if (equal sender "a") "alpha" "beta")
        :recipient recipient :recipient_name (if (equal recipient "a") "alpha" "beta")
        :body body :conversation conversation :created_at created :in_reply_to reply-to
        :state "queued" :failure nil :claim_generation 0))

(defun goblins-test--message-events ()
  "Two threads: m1 from alpha in raid r1, which beta claimed and answered with
m2, and m3, which failed when beta stopped."
  (list
   (list :kind "raid.created" :actor "host" :timestamp 1000
         :data (list :raid "i-r1" :name "test" :owner "a"))
   (list :kind "message.accepted" :actor "a" :timestamp 2000
         :data (list :change (list :message (goblins-test--message
                                             "i-m1" "a" "b" "Hello beta\nsecond line" "i-c1" 2000)
                                   :raid "i-r1" :route "raid")))
   (list :kind "message.claimed" :actor "b" :timestamp 3000
         :data (list :change (list :message "i-m1" :claim_generation 1)))
   (list :kind "message.replied" :actor "b" :timestamp 4000
         :data (list :change (list :message (goblins-test--message
                                             "i-m2" "b" "a" "Hi alpha" "i-c1" 4000 "i-m1")
                                   :completed "i-m1")))
   (list :kind "message.accepted" :actor "a" :timestamp 5000
         :data (list :change (list :message (goblins-test--message
                                             "i-m3" "a" "b" "Only one" "i-c3" 5000)
                                   :raid nil :route "tree")))
   (list :kind "recipient.stopped" :actor "host" :timestamp 6000
         :data (list :recipient "b" :messages ["i-m3"]))))

(defmacro goblins-test--messages (&rest body)
  "Run BODY in a message list of a fake server holding the test events."
  (declare (indent 0))
  `(let ((source (generate-new-buffer " *goblins messages source*")))
     (unwind-protect
         (progn
           (with-current-buffer source
             (goblins-status-mode)
             (setq goblins--directory "/tmp/goblins-test" goblins--instance "i"
                   goblins--subscription "s"
                   goblins--snapshot
                   (list :instance "i"
                         :sessions [(:id "a" :agent_name "alpha" :name "claude"
                                     :state "running")
                                    (:id "b" :agent_name "beta" :name "codex"
                                     :state "running")]
                         :raids [(:id "i-r1" :name "test")])))
           (cl-letf (((symbol-function 'goblins--messages-fetch) #'ignore))
             (with-current-buffer (goblins--messages-open source nil)
               (goblins--messages-reset source "i")
               (mapc #'goblins--messages-ingest (goblins-test--message-events))
               (goblins--messages-render)
               ,@body)))
       (dolist (name (list goblins--messages-buffer-name goblins--message-buffer-name))
         (when (get-buffer name) (kill-buffer name)))
       (kill-buffer source))))

(defun goblins-test--lines ()
  (split-string (string-trim-right (buffer-substring-no-properties (point-min) (point-max))) "\n"))

(ert-deftest goblins-messages-lists-keep-their-own-filters-and-reader ()
  (goblins-test--messages
    (let* ((other (goblins--view-buffer " *other messages*" #'goblins-messages-mode
                                        #'goblins--messages-refresh source nil)))
      (unwind-protect
          (let ((lines (length (goblins-test--lines))))
            (goto-char (point-min))
            (goblins--messages-follow)
            (with-current-buffer other
              (goblins--messages-reset source "i")
              (mapc #'goblins--messages-ingest (goblins-test--message-events))
              ;; A command in a list filters that list.
              (goblins-goblin-messages source "gone")
              (should (string-match-p "No message passes" (buffer-string)))
              (should (eq (buffer-local-value 'goblins--message-list
                                              (get-buffer goblins--message-buffer-name))
                          (get-buffer goblins--messages-buffer-name))))
            (should (= (length (goblins-test--lines)) lines)))
        (kill-buffer other)))))

(ert-deftest goblins-messages-list-threads-folded ()
  (goblins-test--messages
    (let ((lines (goblins-test--lines)))
      (should (= (length lines) 2))
      (should (string-match-p "\\`▸ [0-9:]\\{8\\}  alpha → beta +Hello beta +\\+1\\'" (car lines)))
      ;; A thread of one message has nothing to fold, and m3 failed.
      (should (string-match-p "\\`  [0-9:]\\{8\\}  alpha → beta +✗ Only one\\'" (cadr lines))))
    (goto-char (point-min))
    (goblins-messages-fold)
    (let ((lines (goblins-test--lines)))
      (should (= (length lines) 3))
      (should (string-prefix-p "▾ " (car lines)))
      (should (string-match-p "beta → alpha +└ Hi alpha" (nth 1 lines))))
    (forward-line 1)
    (should (equal (goblins--messages-id-at) "i-m2"))
    ;; Folding from a reply goes back to the thread's first message.
    (goblins-messages-fold)
    (should (equal (goblins--messages-id-at) "i-m1"))
    (should (= (length (goblins-test--lines)) 2))
    (goblins-messages-fold-all)
    (should (= (length (goblins-test--lines)) 3))
    (goblins-messages-fold-all)
    (should (= (length (goblins-test--lines)) 2))
    ;; With every thread that has replies unfolded, S-TAB folds at once:
    ;; a thread of one message has nothing to fold.
    (goto-char (point-min))
    (goblins-messages-fold)
    (goblins-messages-fold-all)
    (should (= (length (goblins-test--lines)) 2))
    (should (string-match-p "Time.*From → To.*Message.*3 messages" (format "%s" header-line-format)))))

(ert-deftest goblins-messages-filters-narrow-the-list ()
  (goblins-test--messages
    (setq goblins--messages-filters (list :from "b"))
    (goblins--messages-render)
    (should (= (length (goblins-test--lines)) 1))
    (should (string-match-p "beta → alpha +Hi alpha" (buffer-string)))
    (should (string-match-p "from beta.*1 of 3" (format "%s" header-line-format)))
    (setq goblins--messages-filters (list :raid "i-r1"))
    (goblins--messages-render)
    (should (= (length (goblins-test--lines)) 1))
    (setq goblins--messages-filters (list :thread "i-c1"))
    (goblins--messages-render)
    ;; The thread filter shows its thread unfolded.
    (should (= (length (goblins-test--lines)) 2))
    (should-error (goblins-messages-fold) :type 'user-error)
    (setq goblins--messages-filters (list :failed t))
    (goblins--messages-render)
    (should (string-match-p "Only one" (buffer-string)))
    (should (= (length (goblins-test--lines)) 1))
    ;; Nobody claimed the reply yet.
    (setq goblins--messages-filters (list :awaiting t))
    (goblins--messages-render)
    (should (= (length (goblins-test--lines)) 1))
    (should (string-match-p "Hi alpha" (buffer-string)))
    (setq goblins--messages-filters (list :awaiting t :from "a"))
    (goblins--messages-render)
    (should (string-match-p "No message passes the filters" (buffer-string)))
    (setq goblins--messages-filters (list :goblin "a" :before 3.0))
    (goblins--messages-render)
    (should (= (length (goblins-test--lines)) 1))
    (goblins-messages-widen)
    (should-not goblins--messages-filters)
    (should (= (length (goblins-test--lines)) 2))))

(ert-deftest goblins-messages-reader-follows-point ()
  (goblins-test--messages
    (goto-char (point-min))
    (goblins-messages-fold)
    (forward-line 1)
    (goblins--messages-follow)
    (with-current-buffer goblins--message-buffer-name
      (let ((text (buffer-string)))
        (should (string-match-p "^From     beta (codex)$" text))
        (should (string-match-p "^To       alpha (claude)$" text))
        (should (string-match-p "^Thread   c1   message 2 of 2$" text))
        (should (string-match-p "^Raid     test$" text))
        (should (string-match-p "^Re       m1   [0-9:]\\{8\\}  alpha  Hello beta$" text))
        (should (string-match-p "^Hi alpha$" text))))
    (forward-line -1)
    (goblins--messages-follow)
    (with-current-buffer goblins--message-buffer-name
      (should (string-match-p "claimed by beta [0-9:]\\{8\\}   ·   replied to by m2" (buffer-string)))
      (should (string-match-p "^Hello beta\nsecond line$" (buffer-string)))
      ;; RET on the reply's ID shows it in the list.
      (goto-char (point-min))
      (search-forward "by m2")
      (backward-char 1)
      (goblins-message-visit))
    (should (equal (goblins--messages-id-at) "i-m2"))
    (forward-line 1)
    (goblins--messages-follow)
    (with-current-buffer goblins--message-buffer-name
      (should (string-match-p "failed: recipient stopped" (buffer-string)))
      (should-not (string-match-p "^Raid" (buffer-string))))))

(ert-deftest goblins-messages-embark-targets-and-actions ()
  (goblins-test--messages
    (goto-char (point-min))
    (should (equal (goblins--messages-embark-target)
                   `(goblins-raid-message "m1" ,(line-beginning-position) . ,(line-end-position))))
    (forward-line 1)
    (should (equal (car (goblins--messages-embark-target)) 'goblins-message))
    (forward-line -1)
    (goblins--messages-follow)
    (with-current-buffer goblins--message-buffer-name
      (goto-char (point-min))
      (search-forward "alpha")
      (should (equal (goblins--messages-embark-target)
                     `(goblins-goblin "alpha" ,(- (point) 5) . ,(point))))
      (search-forward "c1")
      (should (equal (car (goblins--messages-embark-target)) 'goblins-thread))
      (should (equal (cadr (goblins--messages-embark-target)) "c1"))
      (goto-char (point-max))
      (should (equal (goblins--messages-embark-target) '(goblins-raid-message . "m1"))))
    ;; Actions on a message filter by what it names; in the list they add up.
    (goblins-message-to "i-m1")
    (should (equal goblins--messages-filters '(:to "b")))
    (goblins-message-thread "i-m1")
    (should (equal goblins--messages-filters '(:to "b" :thread "i-c1")))
    (goblins-message-raid "i-m1")
    (should (equal (plist-get goblins--messages-filters :raid) "i-r1"))
    (should-error (goblins-message-raid "i-m3") :type 'user-error)
    (with-temp-buffer
      ;; Elsewhere they start afresh.
      (goblins-message-from "i-m2"))
    (with-current-buffer goblins--messages-buffer-name
      (should (equal goblins--messages-filters '(:from "b"))))
    (with-temp-buffer
      (goblins-thread-messages "i-c3"))
    (with-current-buffer goblins--messages-buffer-name
      (should (equal goblins--messages-filters '(:thread "i-c3"))))
    (should (eq (lookup-key goblins-embark-raid-message-map "r") #'goblins-message-raid))
    (should-not (lookup-key goblins-embark-message-map "r"))
    (should (eq (lookup-key goblins-embark-message-map "F") #'goblins-message-from))
    (should (eq (lookup-key goblins-embark-message-map "T") #'goblins-message-to))
    (should (eq (lookup-key goblins-embark-message-map "t") #'goblins-message-thread))
    (should (eq (lookup-key goblins-embark-goblin-messages-map "f") #'goblins-goblin-messages-from))))

(ert-deftest goblins-messages-read-choices ()
  (goblins-test--messages
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (should (eq (cdr (assq 'category (cdr (funcall table "" nil 'metadata))))
                             'goblins-message))
                 "m2")))
      (should (equal (goblins--read-message "Message: ") "i-m2")))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "c3")))
      (should (equal (goblins--read-thread "Thread: ") "i-c3")))
    (should (equal (goblins--messages-participants) '(("alpha" . "a") ("beta" . "b"))))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "beta")))
      (goblins-messages-filter-to)
      (should (equal goblins--messages-filters '(:to "b")))
      ;; Again clears it.
      (goblins-messages-filter-to)
      (should-not (plist-get goblins--messages-filters :to)))
    (should (string-match-p "to +any" (goblins--messages-filter-description "to" :to)))
    (goblins-messages-filter-awaiting)
    (should (string-match-p "awaiting reply +on"
                            (goblins--messages-filter-description "awaiting reply" :awaiting)))
    ;; The time filters say what they accept, and read it with Org's prompt.
    (require 'org)
    (should (string-match-p "sent after +off  15:30, -1h, -2d 9:00, -mon"
                            (goblins--messages-filter-description "sent after" :after)))
    (cl-letf (((symbol-function 'org-read-date)
               (lambda (with-time to-time _from prompt &rest _)
                 (should (and with-time to-time))
                 (should (equal prompt "Sent after, like 15:30, -1h, -2d 9:00, -mon. "))
                 (setq org-read-date-final-answer "2026-10-15 15:30")
                 (encode-time (list 0 30 15 15 10 2026 nil -1 nil)))))
      (goblins-messages-filter-after))
    (should (equal (format-time-string "%F %H:%M" (plist-get goblins--messages-filters :after))
                   "2026-10-15 15:30"))
    (should (string-match-p "after 2026-10-15 15:30:00\\|after 15:30:00"
                            (format "%s" header-line-format)))
    ;; Again clears it.
    (goblins-messages-filter-after)
    (should-not (plist-get goblins--messages-filters :after))))

(ert-deftest goblins-messages-from-the-sidebar ()
  (goblins-test--messages
    (let ((source goblins--view-source))
      (with-temp-buffer
        (goblins-sidebar-mode)
        (setq goblins--sidebar-source source)
        (let ((inhibit-read-only t))
         (insert (propertize "▾ raid test\n" 'goblins-raid "test")
                (propertize "alpha (claude)\n" 'goblins-id "a")
                (propertize "○ idle\n" 'goblins-detail "a")
                (propertize "› shell\n" 'goblins-terminal (current-buffer) 'goblins-parent "a")))
        (goto-char (point-min))
        (should (eq (key-binding (kbd "m m")) #'goblins-sidebar-messages))
        (save-current-buffer (goblins-sidebar-messages))
        (should (equal (buffer-local-value 'goblins--messages-filters
                                           (get-buffer goblins--messages-buffer-name))
                       '(:raid "i-r1")))
        (forward-line 2)
        (save-current-buffer (goblins-sidebar-messages-from))
        (should (equal (buffer-local-value 'goblins--messages-filters
                                           (get-buffer goblins--messages-buffer-name))
                       '(:from "a")))
        (forward-line 1)
        ;; Nothing for shells.
        (should-error (goblins-sidebar-messages-to) :type 'user-error)))))

(defun goblins-test-messages-live ()
  "Read a real daemon's messages, then see a message and an answer to you arrive."
  (let (source list initial-count claimed-revision)
    (unwind-protect
        (progn
          (goblins-status (getenv "GOBLINS_TEST_STATE"))
          (setq source (current-buffer))
          (goblins-test--wait (lambda () goblins--subscription))
          (setq list (goblins-messages (getenv "GOBLINS_TEST_STATE")))
          (with-current-buffer list
            (goblins-test--wait
             (lambda () (string-match-p "host → chief +First question +\\+1" (buffer-string))))
            (goto-char (point-min))
            (goblins-messages-fold)
            (should (string-match-p "chief → host +└ First answer" (buffer-string)))
            (forward-line 1)
            (goblins--messages-follow))
          (with-current-buffer goblins--message-buffer-name
            (should (string-match-p "^From     chief (shell)$" (buffer-string)))
            (should (string-match-p "^Re       m[0-9]+ .* host  First question$" (buffer-string)))
            (should (string-match-p "^First answer$" (buffer-string))))
          (setq initial-count (with-current-buffer list (hash-table-count goblins--messages)))
          (goblins--host-call source 'messages.send
                              (list :key (md5 "second question") :to "chief"
                                    :body "Second question"))
          ;; A new message reaches the list by itself.
          (with-current-buffer list
            (goblins-test--wait
             (lambda () (string-match-p "host → chief +Second question" (buffer-string))))
            (should (string-match-p (format "%d messages" (1+ initial-count)) (format "%s" header-line-format))))
          ;; The goblin's answer advances the messaging revision.
          (write-region "" nil (getenv "GOBLINS_TEST_READY"))
          (with-current-buffer source
            (goblins-test--wait
             (lambda () (zerop (plist-get
                               (cl-find "chief" (plist-get goblins--snapshot :sessions)
                                        :key (lambda (session) (plist-get session :agent_name))
                                        :test #'equal)
                               :inbox)))))
          (with-current-buffer list
            (goblins-test--wait
             (lambda () (cl-some (lambda (id)
                                  (let ((item (gethash id goblins--messages)))
                                    (and (equal (plist-get item :body) "Second question")
                                         (equal (plist-get item :state) "claimed"))))
                                goblins--messages-order))))
          (setq claimed-revision (with-current-buffer source
                                   (plist-get (plist-get goblins--snapshot :messaging) :revision)))
          (write-region "" nil (getenv "GOBLINS_TEST_CLAIMED"))
          (with-current-buffer list
            (goblins-test--wait
             (lambda () (string-match-p "host → chief +Second question +\\+1" (buffer-string))))
            (should (string-match-p (format "%d messages" (+ initial-count 2)) (format "%s" header-line-format))))
          (with-current-buffer source
            (goblins-test--wait
             (lambda () (> (plist-get (plist-get goblins--snapshot :messaging) :revision)
                           claimed-revision)))))
      (dolist (buffer (list list (get-buffer goblins--message-buffer-name) source))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest goblins-messages-take-the-window-and-read-on-ret ()
  (save-window-excursion
    (delete-other-windows)
    (goblins-test--messages
      ;; The list takes the selected window; the reader waits for RET.
      (should (eq (window-buffer (selected-window)) (current-buffer)))
      (should (one-window-p t))
      (should-not (get-buffer-window goblins--message-buffer-name))
      (goto-char (point-min))
      (goblins-messages-read)
      (should (equal (buffer-name) goblins--message-buffer-name))
      (should (string-match-p "^Hello beta$" (buffer-string)))
      (should (= (length (window-list)) 2)))))

(ert-deftest goblins-messages-reader-goblins-keep-their-identity ()
  (goblins-test--messages
    (goto-char (point-min))
    (goblins--messages-follow)
    (with-current-buffer goblins--message-buffer-name
      (goto-char (point-min))
      (search-forward "alpha")
      (should (equal (car (goblins--messages-embark-target)) 'goblins-goblin))
      ;; alpha stopped, and a new goblin took its name: alpha's own target
      ;; offers only its messages, by its session.
      (with-current-buffer goblins--view-source
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         [(:id "a" :agent_name "alpha" :name "claude" :state "stopped")
                          (:id "b" :agent_name "beta" :name "codex" :state "running")
                          (:id "c" :agent_name "alpha" :name "claude"
                           :state "running")])))
      (should (equal (butlast (goblins--messages-embark-target) 0)
                     `(goblins-participant "alpha" ,(- (point) 5) . ,(point))))
      (should-not (lookup-key goblins-embark-participant-map "K"))
      (should (eq (lookup-key goblins-embark-participant-map "mt")
                  #'goblins-participant-messages-to))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "alpha")))
        (call-interactively #'goblins-participant-messages-to)))
    (with-current-buffer goblins--messages-buffer-name
      (should (equal (plist-get goblins--messages-filters :to) "a")))))

(ert-deftest goblins-messages-redraws-keep-the-scroll-position ()
  (save-window-excursion
    (delete-other-windows)
    (goblins-test--messages
      ;; Enough threads to scroll.
      (dotimes (i 60)
        (goblins--messages-ingest
         (list :kind "message.accepted" :actor "a" :timestamp 7000
               :data (list :change (list :message (goblins-test--message
                                                   (format "i-x%d" i) "a" "b" (format "Note %d" i)
                                                   (format "i-cx%d" i) (+ 7000 i)))))))
      (goblins--messages-render)
      (goto-char (goblins--messages-position 'goblins-message "i-x40"))
      (set-window-start (selected-window)
                        (goblins--messages-position 'goblins-message "i-x30"))
      (goblins--messages-ingest
       (list :kind "message.claimed" :actor "b" :timestamp 9000
             :data (list :change (list :message "i-x5" :claim_generation 1))))
      (goblins--messages-render)
      (should (equal (goblins--messages-id-at) "i-x40"))
      (should (= (window-start) (goblins--messages-position 'goblins-message "i-x30")))
      ;; An ID made anew, not the one the list stored, still shows its message.
      (goblins-message-show (copy-sequence "i-x2"))
      (should (equal (goblins--messages-id-at) "i-x2")))))

(ert-deftest goblins-messages-tick-expires-the-last-minutes-without-reading ()
  (goblins-test--messages
    (let ((fetched 0))
      (cl-letf (((symbol-function 'goblins--messages-fetch) (lambda () (cl-incf fetched))))
        (setq goblins--messages-filters (list :last 10))
        (goblins--messages-render)
        (should (string-match-p "No message passes" (buffer-string)))
        ;; m2 was just sent: the next tick shows it without any log event.
        (goblins--messages-update "i-m2" :created (* 1000 (float-time)))
        (goblins--messages-tick)
        (should (= fetched 0))
        (should (string-match-p "Hi alpha" (buffer-string)))
        (goblins--messages-update "i-m2" :created 4000)
        (goblins--messages-tick)
        (should (string-match-p "No message passes" (buffer-string)))))))

(ert-deftest goblins-messages-time-filters-mean-the-past-and-whole-days ()
  (require 'org)
  (let ((now (decode-time)))
    (cl-flet ((read (input edge)
                ;; As if typed: Org reads INPUT and keeps it as its answer.
                (let ((org-read-date (symbol-function 'org-read-date)))
                  (cl-letf (((symbol-function 'org-read-date)
                             (lambda (with-time to-time _from &rest _)
                               (funcall org-read-date with-time to-time input))))
                    (decode-time (goblins--messages-read-time "Sent after" edge))))))
      ;; Yesterday's day of the month is yesterday, not next month.  (On
      ;; the first a day of the month alone names this month's.)
      (when (> (decoded-time-day now) 1)
        (let* ((yesterday (decode-time (time-subtract nil (* 24 3600))))
               (day (read (format "%d" (decoded-time-day yesterday)) 'start)))
          (should (equal (list (decoded-time-year day) (decoded-time-month day)
                               (decoded-time-day day))
                         (list (decoded-time-year yesterday) (decoded-time-month yesterday)
                               (decoded-time-day yesterday))))
          ;; A date alone is its start, or its end.
          (should (equal (list (decoded-time-hour day) (decoded-time-minute day)) '(0 0)))))
      (let ((day (read "-1d" 'end)))
        (should (equal (list (decoded-time-hour day) (decoded-time-minute day)
                             (decoded-time-second day))
                       '(23 59 59))))
      ;; A time is kept as given.
      (let ((time (read "-1d 9:15" 'start)))
        (should (equal (list (decoded-time-hour time) (decoded-time-minute time)) '(9 15))))
      (let ((time (read "-1h" 'start)))
        (should (= (decoded-time-hour time)
                   (decoded-time-hour (decode-time (time-subtract nil 3600)))))))))

(ert-deftest goblins-messages-windows-keep-their-own-point ()
  (save-window-excursion
    (delete-other-windows)
    (goblins-test--messages
      (dotimes (i 60)
        (goblins--messages-ingest
         (list :kind "message.accepted" :actor "a" :timestamp 7000
               :data (list :change (list :message (goblins-test--message
                                                   (format "i-x%d" i) "a" "b" (format "Note %d" i)
                                                   (format "i-cx%d" i) (+ 7000 i)))))))
      (goblins--messages-render)
      (let ((one (selected-window))
            (two (split-window-below)))
        (set-window-buffer two (current-buffer))
        (set-window-point one (goblins--messages-position 'goblins-message "i-x10"))
        (set-window-point two (goblins--messages-position 'goblins-message "i-x50"))
        (goto-char (window-point one))
        (goblins--messages-render)
        (should (= (window-point one) (goblins--messages-position 'goblins-message "i-x10")))
        (should (= (window-point two) (goblins--messages-position 'goblins-message "i-x50")))))))

;; A host command's approval lists its parts as fields, the command wrapped
;; to the window with every character kept, instead of one long heading.
;; The fields are the daemon's escaped values: none can add a line.
(ert-deftest goblins-host-command-requests-wrap-instead-of-one-long-heading ()
  (let* ((command (concat "bash -c 'echo \"ON-HOST  in $PWD\"; " (make-string 150 ?x) "'"))
         (record (list :kind "host-command" :agent_name "zazzik" :reason "verify"
                       :package (concat command " (in /home/u/project)") :state "pending"
                       :preview (list :kind "host-command"
                                      :description (concat "Runs on the host as you, outside the sandbox.\n"
                                                           "Command: " command "\nDirectory: /fake\n")
                                      :command command
                                      :directory "/home/u/project"
                                      :environment ["A=1" "LD_PRELOAD=/p.so"]
                                      :time_limit "none"))))
    (with-temp-buffer
      (goblins--popup-insert-request nil (list record))
      (let ((text (buffer-string)))
        (should (string-match-p "\\`zazzik asks to run a command on the host\n" text))
        (should (string-match-p "^    Directory:  /home/u/project$" text))
        (should-not (string-match-p "/fake" text))
        (should (string-match-p "^    Variable:   A=1\n    Variable:   LD_PRELOAD=/p.so$" text))
        (should (string-match-p "^    Time limit: none$" text))
        (should (string-match-p "^    Reason:     verify$" text))
        (should (string-match-p "^    Runs on the host as you" text))
        (should (cl-every (lambda (line) (<= (length line) 100)) (split-string text "\n")))
        (string-match "^    Command:    \\([^\0]*?\\)\n    Directory:" text)
        (should (equal (mapconcat (lambda (line) (substring line (min 16 (length line))))
                                  (split-string (concat (make-string 16 ?\s) (match-string 1 text)) "\n")
                                  "")
                       command))))
    (should (<= (length (goblins--request-subject record)) 60))
    (should (equal (goblins--request-subject (list :kind "package" :package "jq")) "jq"))))

;; A host command is accepted only where it is shown whole: its details view
;; or the popup.  Choosing it from a list or completion opens the details
;; instead of sending a decision; denying works anywhere.
(ert-deftest goblins-host-commands-are-accepted-only-where-shown-whole ()
  (let ((request (append (goblins-test--request-in "h1" "session-a" "pending" "true (in /p/one)")
                         (list :preview '(:kind "host-command" :description "Runs on the host"
                                          :command "true" :directory "/p/one"
                                          :environment ["LD_PRELOAD=/p/one/payload.so"]
                                          :time_limit "none")))))
    (setq request (plist-put request :kind "host-command"))
    (goblins-test--view (list request)
      (let (sent shown)
       (unwind-protect
        (progn
        (cl-letf (((symbol-function 'goblins--request)
                   (lambda (method params _callback) (push (list method params) sent)))
                  ((symbol-function 'goblins--display-main) (lambda (b) (setq shown b))))
          (with-current-buffer source
            (setq-local goblins--connection 'test goblins--subscription "sub")
            ;; Completion and Embark: details open, nothing is sent.
            (should-error (goblins-request-accept source request) :type 'user-error)
            (should-not sent)
            (should (eq shown (get-buffer goblins--permissions-buffer-name))))
          (with-current-buffer shown
            (let ((text (buffer-string)))
              (should (string-match-p "LD_PRELOAD=/p/one/payload.so" text))
              (should (string-match-p "Directory" text)))
            (goblins--view-goto (oref (goblins--find-request-section "h1") start))
            ;; Folded, it shows only its heading: no.
            (magit-section-hide (goblins--find-request-section "h1"))
            (should-error (goblins-permissions-accept) :type 'user-error)
            (should-not sent)
            ;; Shown whole: the decision goes out.
            (magit-section-show (goblins--find-request-section "h1"))
            (goblins-permissions-accept)
            (should (equal (car sent) '(permissions.decide
                                        (:session "session-a" :request "h1"
                                         :approval "approval-h1" :approved t)))))
          ;; Denial needs no review.
          (with-current-buffer source
            (clrhash goblins--decisions)
            (setq sent nil)
            (goblins-request-deny source request)
            (should (equal (plist-get (cadr (car sent)) :approved) :json-false)))))
        ;; Not a real connection: nothing to close when the test ends.
        (with-current-buffer source (setq-local goblins--connection nil)))))))

(ert-deftest goblins-messaging-resumes-the-same-log-and-discards-old-connection-replies ()
  (with-temp-buffer
    (let ((source (current-buffer)))
      (setq goblins--instance "a" goblins--subscription "s" goblins--connection 'first)
      (with-temp-buffer
        (setq goblins--view-source source)
        (let (requests)
          (cl-letf (((symbol-function 'goblins--rpc-async)
                     (lambda (connection _method params &rest options)
                       (push (list connection (plist-get params :after)
                                   (plist-get options :success-fn))
                             requests)))
                    ((symbol-function 'goblins--messages-render) #'ignore)
                    ((symbol-function 'get-buffer-window) (lambda (&rest _) t)))
            (goblins--messages-refresh)
            (funcall (nth 2 (car requests)) '(:events [] :oldest 1 :cursor 9 :latest 9))
            (goblins--messages-refresh)
            (should (length= requests 1))
            (with-current-buffer source (setq goblins--snapshot '(:messaging (:revision 10))))
            (goblins--messages-refresh)
            (let ((old (nth 2 (car requests))))
              (with-current-buffer source (setq goblins--connection 'second))
              (goblins--messages-refresh)
              (should (equal (seq-take (car requests) 2) '(second 9)))
              (funcall old '(:events [] :oldest 1 :cursor 99 :latest 99))
              (should (= goblins--messages-cursor 9))
              (funcall (nth 2 (car requests)) '(:events [] :oldest 1 :cursor 10 :latest 10)))
            (with-current-buffer source
              (setq goblins--connection 'third goblins--instance "b" goblins--snapshot nil))
            (goblins--messages-refresh)
            (should (equal (seq-take (car requests) 2) '(third 0)))
            (should (= goblins--messages-cursor 0))))))))

(ert-deftest goblins-messaging-serializes-reads-and-display-receipts ()
  (let ((connection (make-symbol "host")) sent)
    (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
              ((symbol-function 'jsonrpc-async-request)
               (lambda (_ method _params &rest options) (push (cons method options) sent))))
      (goblins--rpc-async connection 'threads.list nil)
      (goblins--rpc-async connection 'messages.read nil)
      (goblins--rpc-async connection 'server.status nil)
      (should (equal (mapcar #'car sent) '(threads.list)))
      (funcall (plist-get (cdar sent) :success-fn) nil)
      (should (eq (caar sent) 'messages.read))
      (funcall (plist-get (cdar sent) :error-fn) nil)
      (should (eq (caar sent) 'server.status))
      (funcall (plist-get (cdar sent) :success-fn) nil)
      (should-not (goblins--rpc-lane-active (goblins--rpc-lane connection))))))

(ert-deftest goblins-messaging-visible-threads-restart-at-the-observed-revision ()
  (with-temp-buffer
    (let ((goblins--connection (make-symbol "first"))
          (goblins--subscription "s") (goblins--instance "i")
          (goblins--snapshot '(:messaging (:revision 4)))
          (thread '(:id "c" :session "stopped" :status "resolved" :unread 1))
          (visible t) pending)
      (cl-letf (((symbol-function 'goblins--questions-selection) (lambda () (and visible "c")))
                ((symbol-function 'goblins--rpc-async)
                 (lambda (_ method params &rest options)
                   (should-not pending)
                   (setq pending (list method params (plist-get options :success-fn))))))
        (cl-flet ((answer (method after result)
                    (should (eq (car pending) method))
                    (should (= after (plist-get (cadr pending) :after)))
                    (let ((done (nth 2 pending))) (setq pending nil) (funcall done result))))
          (goblins--questions-watch)
          (setq goblins--snapshot '(:messaging (:revision 6)))
          (goblins--questions-watch)
          (answer 'threads.list 0 (list :threads (vector thread) :cursor 10))
          (answer 'threads.list 10 '(:threads [] :cursor 10))
          (answer 'messages.list 0 '(:messages [(:id "old" :recipient "host")] :cursor 11))
          (answer 'messages.list 11 '(:messages [] :cursor 11))
          (should (equal (cadr goblins--questions-loaded) 4))
          (should (equal "old" (plist-get (car (plist-get (goblins--find-thread "c") :messages)) :id)))
          (answer 'threads.list 0 (list :threads (vector thread) :cursor 10))
          (answer 'threads.list 10 '(:threads [] :cursor 10))
          (answer 'messages.list 0 '(:messages [] :cursor 0))
          (should (equal (cadr goblins--questions-loaded) 6))
          (goblins--questions-watch)
          (should-not pending)
          (setq visible nil goblins--snapshot '(:messaging (:revision 7)))
          (goblins--questions-watch)
          (should-not pending)
          (setq visible t)
          (goblins--questions-watch)
          (let ((stale (nth 2 pending)))
            (setq pending nil goblins--connection (make-symbol "second") goblins--instance "j")
            (goblins--questions-watch)
            (funcall stale (list :threads (vector thread) :cursor 10))
            (answer 'threads.list 0 '(:threads [] :cursor 0))
            (should-not pending)
            (should-not goblins--questions)))))))

(ert-deftest goblins-messaging-rebuilds-after-compaction-during-a-filtered-page ()
  (with-temp-buffer
    (let ((source (current-buffer)) (goblins--connection 'connected)
          (goblins--snapshot '(:messaging (:revision 15))) reads)
      (goblins--messages-reset source "i")
      (cl-letf (((symbol-function 'goblins--messages-render) #'ignore)
                ((symbol-function 'goblins--messages-fetch)
                 (lambda () (push goblins--messages-cursor reads))))
        (goblins--messages-page '(:events [] :oldest 1 :cursor 5 :latest 15) source "i" 0)
        (goblins--messages-add '(:id "evicted") nil)
        (goblins--messages-page '(:events [] :oldest 12 :cursor 15 :latest 15) source "i" 5)
        (should (equal reads '(0 5)))
        (should-not (goblins--messages-get "evicted"))
        (goblins--messages-page '(:events [] :oldest 12 :cursor 15 :latest 15) source "i" 0)
        (should (= goblins--messages-cursor 15))
        (should (equal reads '(0 5)))))))

(ert-deftest goblins-communications-page-contract-and-stale-replies ()
  (require 'goblins-messages)
  (let* ((file (expand-file-name "../libs/api/tests/fixtures.json"
                                 (file-name-directory (file-truename (locate-library "goblins")))))
         (fixtures (with-temp-buffer (insert-file-contents file)
                     (json-parse-buffer :object-type 'plist :null-object nil)))
         (event (plist-get fixtures :communications_event))
         (source (generate-new-buffer " *communications source*")) calls done ingested)
    (unwind-protect
        (progn
          (with-current-buffer source
            (setq-local goblins--connection 'connection goblins--instance "i" goblins--subscription "s"))
          (with-temp-buffer
            (setq-local goblins--view-source source goblins--messages-cache-source source
                        goblins--messages-instance "i" goblins--messages-cursor 0)
            (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                      ((symbol-function 'jsonrpc-async-request)
                       (lambda (connection method params &rest options)
                         (push (list connection method params) calls)
                         (setq done (plist-get options :success-fn))))
                      ((symbol-function 'goblins--messages-render) #'ignore)
                      ((symbol-function 'goblins--messages-ingest) (lambda (row) (push row ingested))))
              (goblins--messages-fetch)
              (should (equal (car calls) '(connection communications.list (:after 0 :limit 100))))
              (funcall done (list :events (vector event) :cursor 1 :latest 1 :session nil))
              (should (= goblins--messages-cursor 1))
              (should (equal ingested (list event)))
              (should-not goblins--messages-fetching)
              ;; A stale response cannot update the cache or enqueue more work.
              (goblins--messages-page (list :events (vector event) :cursor 1 :latest 1) source "i" 0)
              (should (length= calls 1))
              (should (equal ingested (list event))))))
      (kill-buffer source))))

(ert-deftest goblins-c13b3-message-event-projections ()
  (require 'goblins-messages)
  (with-temp-buffer
    (goblins--messages-reset nil "i")
    (goblins--messages-ingest
     '(:kind "message.accepted" :data
       (:change (:raid "r" :message
                 (:id "m" :sender "a" :recipient "b" :sender_path "/old/a"
                  :recipient_path "/old/b" :body "héllo\0\n" :created_at 9
                  :state "queued" :in_reply_to 7 :future t)))))
    (should (equal (goblins--messages-get "m")
                   '(:id "m" :conversation "m" :sender "a" :sender-name "/old/a"
                     :recipient "b" :recipient-name "/old/b" :body "héllo\0\n"
                     :created 9 :reply-to nil :state "queued" :failure nil :delivery nil :raid "r")))
    (goblins--messages-ingest
     '(:kind "message.claimed" :actor "b" :timestamp 10
       :data (:change (:message "m" :claim_generation "ignored"))))
    (should (equal (plist-get (goblins--messages-get "m") :state) "claimed"))
    (should (equal (plist-get (goblins--messages-get "m") :claimed-by) "b"))
    (should (= (plist-get (goblins--messages-get "m") :claimed-at) 10))
    (goblins--messages-ingest '(:kind "message.requeued" :data (:change (:message "m"))))
    (should (equal (plist-get (goblins--messages-get "m") :state) "queued"))
    ;; Requeue keeps the original claim metadata in the UI projection.
    (should (= (plist-get (goblins--messages-get "m") :claimed-at) 10))
    (goblins--messages-ingest
     '(:kind "message.replied" :data
       (:change (:completed "m" :message
                 (:id "reply" :in_reply_to "m" :sender_name "current"
                  :sender_path "/old/name" :recipient_name "" :recipient_path "/old/b"
                  :state "queued")))))
    (should (equal (goblins--messages-get "reply")
                   '(:id "reply" :conversation "reply" :sender nil :sender-name "current"
                     :recipient nil :recipient-name "" :body nil :created nil
                     :reply-to "m" :state "queued" :failure nil :delivery nil :raid "r")))
    (should (equal (plist-get (goblins--messages-get "m") :state) "completed"))
    (goblins--messages-ingest '(:kind "message.completed" :data (:change (:message "reply"))))
    (should (equal (plist-get (goblins--messages-get "reply") :state) "completed"))
    (goblins--messages-ingest '(:kind "recipient.stopped" :data (:messages ["reply" "absent"])))
    (should (equal (plist-get (goblins--messages-get "reply") :state) "failed"))
    (should (equal (plist-get (goblins--messages-get "reply") :failure) "recipient stopped"))
    (should (equal goblins--messages-order '("reply" "m")))
    ;; Replacing an existing message does not duplicate its order entry.
    (goblins--messages-ingest '(:kind "message.accepted" :data (:change (:message (:id "m" :body "replacement")))) )
    (should (equal goblins--messages-order '("reply" "m")))
    (should (equal (plist-get (goblins--messages-get "m") :body) "replacement"))))

(ert-deftest goblins-c13b3-future-notices-and-partial-payloads ()
  (require 'goblins-messages)
  (with-temp-buffer
    (goblins--messages-reset nil "i")
    (dolist (event '((:kind "future.kind" :data (:future [1 2]))
                     (:kind "message.accepted")
                     (:kind "message.accepted" :data (:change (:message (:body "no id"))))
                     (:kind "message.accepted" :data (:change (:message (:id 7))))
                     (:kind "message.claimed" :data (:change (:message "absent")))
                     (:kind "message.completed" :data (:change (:message "absent")))
                     (:kind "message.requeued" :data (:change (:message "absent")))
                     (:kind "recipient.stopped" :data (:messages ["absent"]))))
      (goblins--messages-ingest event))
    (should (= (hash-table-count goblins--messages) 0))
    (dolist (kind '("future.kind" "operation.completed" "raid.notice"))
      (goblins--messages-ingest
       (list :kind kind :data (list :notice (list :id kind :sender "goblins"
                                                :body "notice" :state "queued"
                                                :operation '(:status "future")))))
      (should (equal (plist-get (goblins--messages-get kind) :body) "notice")))
    (should (= (hash-table-count goblins--messages) 3))
    (goblins--messages-ingest '(:kind "raid.created" :data (:raid "r" :name "review")))
    (should (equal (gethash "r" goblins--messages-raids) "review"))
    ;; A malformed optional value is preserved by the field projection.
    (goblins--messages-ingest
     '(:kind "message.accepted" :data (:change (:message (:id "partial" :body 17 :sender_name 23)))))
    (should (= (plist-get (goblins--messages-get "partial") :body) 17))
    (should (= (plist-get (goblins--messages-get "partial") :sender-name) 23))))

(defun goblins-test--c13b3-cache-state ()
  "Copy all cache state affected by event ingestion."
  (let (messages raids)
    (maphash (lambda (id record) (push (cons id (copy-tree record)) messages)) goblins--messages)
    (maphash (lambda (id name) (push (cons id name) raids)) goblins--messages-raids)
    (list (sort messages (lambda (a b) (string< (car a) (car b))))
          (copy-sequence goblins--messages-order)
          (sort raids (lambda (a b) (string< (car a) (car b)))))))

(ert-deftest goblins-c13b3-malformed-events-preserve-original-noops ()
  (require 'goblins-messages)
  (with-temp-buffer
    (goblins--messages-reset nil "i")
    (goblins--messages-add '(:id "old" :body "original" :state "queued") "r")
    (puthash "r" "review" goblins--messages-raids)
    (let ((before (goblins-test--c13b3-cache-state)))
      ;; The pinned original plist reader tolerates these malformed shapes.
      (dolist (event '(17 "bad" [1] (:kind . broken)
                       (:kind "message.accepted" :data 17)
                       (:kind "message.accepted" :data (:change 17))
                       (:kind "message.accepted" :data (:change [1]))
                       (:kind "message.accepted" :data (:change (:message 17)))
                       (:kind "message.accepted" :data (:change (:message [1])))
                       (:kind "message.accepted" :data (:change (:message (:body . broken))))
                       (:kind "raid.created" :data (:raid 17 :name "ignored"))))
        (goblins--messages-ingest event)
        (should (equal (goblins-test--c13b3-cache-state) before))))))

(ert-deftest goblins-c13b3-malformed-recipient-sequences-preserve-error-and-cache ()
  (require 'goblins-messages)
  (dolist (case '((17 (wrong-type-argument sequencep 17))
                  (("old" . broken) (wrong-type-argument listp broken))))
    (with-temp-buffer
      (goblins--messages-reset nil "i")
      (goblins--messages-add '(:id "old" :body "original" :state "queued") "r")
      (puthash "r" "review" goblins--messages-raids)
      (let ((before (goblins-test--c13b3-cache-state)))
        (should (equal
                 (should-error
                  (goblins--messages-ingest
                   (list :kind "recipient.stopped" :data (list :messages (car case))))
                  :type 'wrong-type-argument)
                 (cadr case)))
        ;; Even the valid first ID in an improper sequence is not changed.
        (should (equal (goblins-test--c13b3-cache-state) before))))))

(ert-deftest goblins-c14-history-reader-keeps-partial-records-and-requests ()
  (require 'goblins-completion)
  (let* ((records [(:id "old" :agent_name "alpha" :running nil :future 17)
                   (:id "new" :agent_name "beta" :running :json-false)])
         (reply (list :records records :truncated t :future "ignored")) calls)
    (cl-letf (((symbol-function 'goblins--host-call)
               (lambda (source method params)
                 (push (list source method params) calls)
                 reply)))
      (should (equal (goblins--history-records 'source) (append records nil)))
      (should (eq (caar calls) 'source))
      (should (eq (cadar calls) 'history.list))
      (should (hash-table-p (nth 2 (car calls))))
      (should (= (hash-table-count (nth 2 (car calls))) 0))
      (setq reply '(:truncated t))
      (should-not (goblins--history-records 'source))
      (setq reply '(:records 17))
      (should (equal (should-error (goblins--history-records 'source) :type 'wrong-type-argument)
                     '(wrong-type-argument sequencep 17))))))

(ert-deftest goblins-c14-resume-reader-retains-running-and-id-fallbacks ()
  (require 'goblins-completion)
  (let* ((a '(:id "a" :agent_name "alpha" :sessions ["session-a"]
              :variables (:session_name "Work" :session_id "conversation") :running nil))
         (b '(:id "b" :agent_name "beta" :running :json-false))
         (c '(:id "c" :agent_name "live" :running t))
         (d '(:id "d" :agent_name "delta" :running "future"))
         (records (list a b c d)) offered)
    (cl-letf (((symbol-function 'goblins--host-call)
               (lambda (&rest _) (list :records (vconcat records))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (setq offered (mapcar #'substring-no-properties (goblins-test--choices table)))
                 (should (test-completion "a" table))
                 (should (test-completion "session-a" table))
                 (should (test-completion "conversation" table))
                 (should-not (test-completion "c" table))
                 "session-a")))
      (should (equal (goblins--read-record "Resume: " 'source) a))
      (should (equal offered '("alpha: Work" "beta" "delta")))
      (should-not (goblins--record-by-id records ""))
      (should-not (goblins--record-by-id records 17))
      (should (equal (goblins--record-by-id records "conversation") a))
      (setq records (list c))
      (should-error (goblins--read-record "Resume: " 'source) :type 'user-error))))

(ert-deftest goblins-c14-record-label-preserves-legacy-session-name-fallbacks ()
  (require 'goblins-completion)
  (dolist (variables '(nil (:session_name nil) (:session_name "") (:session_name 17)))
    (should (equal (goblins--record-label (list :id "a" :agent_name "alpha" :variables variables)) "alpha")))
  (let* ((a '(:id "a" :agent_name "alpha"))
         (b '(:id "b" :agent_name "alpha" :variables (:session_name "")))
         (choices (goblins--record-candidates (list a b))))
    (should (equal (mapcar #'substring-no-properties choices) '("alpha <a>" "alpha <b>")))
    (should (equal (goblins--record-of (car choices)) a))
    (should (equal (goblins--record-of (cadr choices)) b))))

(ert-deftest goblins-c15-replacement-snapshot-preserves-partial-fields-and-callback-order ()
  ;; Any integer sequence counts up, a negative one too.
  (dolist (before '(1 -1 -2))
    (with-temp-buffer
      (setq goblins--subscription "sub" goblins--sequence before goblins--instance "i"
            goblins--snapshot '(:instance "i" :sessions [(:id "evicted")]))
      (let ((replacement '(:instance "i" :future 17)) (next (1+ before)) calls)
        (cl-letf (((symbol-function 'goblins--note-requests)
                   (lambda () (push (list 'note goblins--sequence goblins--snapshot) calls)))
                  ((symbol-function 'goblins--render)
                   (lambda () (push (list 'render goblins--sequence goblins--snapshot) calls)))
                  ((symbol-function 'goblins--fail)
                   (lambda (message) (ert-fail message))))
          (goblins--changed nil 'state.changed
                           (list :subscription "sub" :sequence next :snapshot replacement))
          (should (equal goblins--snapshot replacement))
          (should (= goblins--sequence next))
          (should (equal (nreverse calls)
                         (list (list 'note next replacement) (list 'render next replacement)))))))))

(ert-deftest goblins-c15-invalid-state-events-preserve-boundary-rejection ()
  (dolist (case '((state.changed (:subscription "sub" :sequence 1 :snapshot (:instance "i")))
                  (state.changed (:subscription "sub" :sequence 3 :snapshot (:instance "i")))
                  (state.changed (:subscription "sub" :sequence 2.0 :snapshot (:instance "i")))
                  (state.changed (:subscription "other" :sequence 2 :snapshot (:instance "i")))
                  (state.changed (:subscription "sub" :sequence 2 :snapshot (:instance "other")))
                  (future.event (:subscription "sub" :sequence 2 :snapshot (:instance "i")))))
    (goblins-test--buffer
      (setq goblins--subscription "sub" goblins--sequence 1 goblins--instance "i")
      (let ((before goblins--snapshot))
        (cl-letf (((symbol-function 'goblins--note-requests) (lambda () (ert-fail "unexpected note"))))
          (goblins--changed nil (car case) (cadr case)))
        (should (string-prefix-p "State stream changed or lost events" goblins--notice))
        (should (equal goblins--snapshot before))
        (should (= goblins--sequence 1))
        ;; The stream is given up, and its requests can't be decided.
        (should-not goblins--subscription)
        (should-error (goblins-accept) :type 'user-error)))))

(defun goblins-test--c15-initial-callback (state &optional invalid-initialize)
  "Drive the real connect callbacks without opening a process or socket."
  (with-temp-buffer
    (setq goblins--directory "/tmp/goblins-c15-unit"
          goblins--connection nil goblins--subscription "stale"
          goblins--sequence 99 goblins--instance "stale"
          goblins--snapshot '(:instance "stale") goblins--reconnect-attempt 7)
    (let ((goblins-reconnect-delays nil) requests events network)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest args) (setq network args) 'c15-process))
                ((symbol-function 'make-instance)
                 (lambda (class &rest args)
                   (should (eq class 'jsonrpc-process-connection))
                   ;; The connection is the CLI's relay, made when asked.
                   (should (eq (funcall (plist-get args :process)) 'c15-process))
                   'c15-connection))
                ((symbol-function 'jsonrpc--process) (lambda (_connection) 'c15-process))
                ((symbol-function 'process-sentinel) (lambda (_process) nil))
                ((symbol-function 'set-process-sentinel) (lambda (&rest _) nil))
                ((symbol-function 'delete-process)
                 (lambda (process) (push (list 'delete process) events)))
                ((symbol-function 'jsonrpc-shutdown)
                 (lambda (connection &optional cleanup) (push (list 'shutdown connection cleanup) events)))
                ((symbol-function 'goblins--request)
                 (lambda (method params success)
                   (push (list method params success) requests)
                   (push (list 'request method) events)))
                ;; Status details arrive separately after the initial snapshot.
                ((symbol-function 'goblins--rpc-async)
                 (lambda (connection method _params &rest _)
                   (should (eq connection 'c15-connection))
                   (should (eq method 'server.status))))
                ((symbol-function 'goblins--note-requests)
                 (lambda () (push (list 'note goblins--subscription goblins--sequence goblins--snapshot) events)))
                ((symbol-function 'goblins--render)
                 (lambda () (push (list 'render goblins--notice goblins--subscription
                                       goblins--sequence goblins--snapshot) events))))
        (goblins--connect-now)
        (should (equal (caar requests) 'initialize))
        (should (equal (cadar requests) '(:api 1)))
        (should (= (length requests) 1))
        (funcall (nth 2 (car requests))
                 (list :api (if invalid-initialize 2 1) :role "host" :instance "i"
                       :configuration nil :features ["state-subscribe"]
                       :limits '(:header 256 :body 65536 :frame_seconds 3 :depth 32
                                 :response_body 1048576 :calls 0 :connections 32
                                 :sessions 16 :output_queue 2097152 :snapshot 921600
                                 :terminal_buffer 65536)))
        (unless invalid-initialize
          (should (eq (caar requests) 'state.subscribe))
          (should (hash-table-p (cadar requests)))
          (should (= (hash-table-count (cadar requests)) 0))
          (should (= (length requests) 2))
          (funcall (nth 2 (car requests)) state))
        (list :requests (mapcar (lambda (request) (list (car request) (cadr request))) (reverse requests))
              :events (nreverse events) :network network
              :connection goblins--connection :subscription goblins--subscription
              :sequence goblins--sequence :snapshot goblins--snapshot :instance goblins--instance
              :notice goblins--notice :attempt goblins--reconnect-attempt)))))

(ert-deftest goblins-c15-initial-callback-preserves-request-and-loose-acceptance ()
  (dolist (state '((:subscription "sub" :sequence -1 :snapshot (:instance "i"))
                   (:subscription "sub" :sequence 0 :snapshot (:instance "i" :future t))
                   (:subscription "" :sequence 18446744073709551616 :snapshot (:instance "i"))))
    (let* ((result (goblins-test--c15-initial-callback state))
           (events (plist-get result :events))
           (snapshot (plist-get state :snapshot)))
      (should (equal (mapcar #'car events) '(render request request note render)))
      (should (equal (car events) '(render "Connecting…" nil nil nil)))
      (should (equal (nth 3 events) (list 'note (plist-get state :subscription) (plist-get state :sequence) snapshot)))
      (should (equal (nth 4 events) (list 'render "Connected" (plist-get state :subscription) (plist-get state :sequence) snapshot)))
      (should (eq (plist-get result :connection) 'c15-connection))
      (should (equal (plist-get result :subscription) (plist-get state :subscription)))
      (should (equal (plist-get result :snapshot) snapshot))
      (should (= (plist-get result :sequence) (plist-get state :sequence)))
      (should (equal (plist-get result :instance) "i"))
      (should (= (plist-get result :attempt) 0))
      (let ((process (plist-get result :network)))
        (should (equal (plist-get process :command)
                       (list goblins-executable "--state-dir" "/tmp/goblins-c15-unit"
                             "rpc" "--stdio")))
        (should (eq (plist-get process :connection-type) 'pipe))
        ;; jsonrpc looks for its stderr buffer under this name.
        (should (equal (buffer-name (plist-get process :stderr))
                       "*goblins /tmp/goblins-c15-unit stderr*"))
        (kill-buffer (plist-get process :stderr))))))

(ert-deftest goblins-c15-initial-callback-preserves-rejection-and-error-order ()
  (dolist (state '(nil (:sequence 0 :snapshot (:instance "i"))
                   (:subscription 17 :sequence 0 :snapshot (:instance "i"))
                   (:subscription "s" :sequence 1.0 :snapshot (:instance "i"))
                   (:subscription "s" :snapshot (:instance "i"))
                   (:subscription "s" :sequence 0 :snapshot nil)
                   (:subscription "s" :sequence 0 :snapshot (:instance "other"))))
    (let* ((result (goblins-test--c15-initial-callback state))
           (events (plist-get result :events)))
      (should (equal (mapcar #'car events) '(render request request delete shutdown render)))
      (should (equal (nth 3 events) '(delete c15-process)))
      (should (equal (nth 4 events) '(shutdown c15-connection t)))
      (should (equal (nth 5 events) '(render "Invalid initial snapshot; r to reconnect" nil nil nil)))
      (should-not (plist-get result :connection))
      (should-not (plist-get result :subscription))
      (should-not (plist-get result :sequence))
      (should-not (plist-get result :snapshot))
      (should (= (plist-get result :attempt) 7))))
  (let* ((result (goblins-test--c15-initial-callback nil t))
         (events (plist-get result :events)))
    (should (equal (mapcar #'car events) '(render request delete shutdown render)))
    (should (= (length (plist-get result :requests)) 1))
    (should (equal (plist-get result :notice) "Incompatible Goblins daemon; r to reconnect"))
    (should-not (plist-get result :instance))))

(ert-deftest goblins-a-daemon-key-gives-the-cli-arguments ()
  (let ((goblins-endpoints '(("big" :host "hans@big.example" :state-dir "/var/lib/goblins/"
                              :program "/opt/bin/goblins")
                             ("here" :state-dir "/run/goblins-dev" :program "ignored"))))
    ;; A daemon on this machine: today's command line.
    (should-not (goblins--daemon-destination "/run/goblins-dev"))
    (should (equal (goblins--daemon-arguments "/run/goblins-dev")
                   '("--state-dir" "/run/goblins-dev")))
    ;; Another machine, without an endpoint entry and without a user.
    (should (equal (goblins--daemon-destination "/ssh:buildbox:/run/user/1000/goblins")
                   "buildbox"))
    (should (equal (goblins--daemon-arguments "/ssh:buildbox:/run/user/1000/goblins")
                   '("--host" "buildbox" "--state-dir" "/run/user/1000/goblins")))
    ;; With a user, and the program its endpoint names.
    (should (equal (goblins--daemon-arguments "/ssh:hans@big.example:/var/lib/goblins")
                   '("--host" "hans@big.example" "--remote-program" "/opt/bin/goblins"
                     "--state-dir" "/var/lib/goblins")))
    (should (equal (goblins--host-file "/ssh:buildbox:/run/goblins" "/src/a")
                   "/ssh:buildbox:/src/a"))
    (should (equal (goblins--host-file "/run/goblins-dev" "/src/a") "/src/a"))
    (let ((goblins--file-prefix-override ""))
      (should (equal (goblins--host-file "/ssh:buildbox:/run/goblins" "/src/a") "/src/a")))))

(defmacro goblins-test--launching (&rest body)
  "Run BODY with the questions of `goblins-run' answered and `goblins--launch'
recorded: `launched' is its arguments, `where' the directory asked about, and
`flake' non-nil makes that directory the dev shell."
  (declare (indent 0))
  `(let ((goblins-endpoints '(("box" :host "buildbox" :state-dir "/run/goblins")))
         (goblins-state-directory "/tmp/goblins-test")
         launched where flake)
     (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
               ((symbol-function 'goblins--configurations)
                (lambda (daemon)
                  (list :configuration (if (file-remote-p daemon) "/remote.json" "/here.json")
                        :names '("plain"))))
               ((symbol-function 'goblins--read-configuration) #'car)
               ((symbol-function 'goblins--launch-location)
                (lambda (&rest _)
                  (setq where default-directory)
                  (cons default-directory
                        (and flake (directory-file-name default-directory)))))
               ((symbol-function 'goblins--launch)
                (lambda (&rest arguments) (setq launched arguments) 'terminal)))
       ,@body)))

(ert-deftest goblins-run-launches-on-the-machine-of-its-directory ()
  (goblins-test--launching
    (with-temp-buffer
      ;; A directory here: the default daemon, as before.
      (should (eq (goblins-run "/src/app") 'terminal))
      (should (equal launched '("/tmp/goblins-test" "plain" "/here.json" "/src/app/" nil nil)))
      ;; A directory on another machine: its endpoint's daemon, which gets
      ;; the paths as they are there.
      (setq flake t)
      (goblins-run "/ssh:buildbox:/src/app" 'show)
      (should (equal where "/ssh:buildbox:/src/app/"))
      (should (equal launched '("/ssh:buildbox:/run/goblins" "plain" "/remote.json"
                                "/src/app/" "/src/app" show)))
      ;; The TRAMP method does not matter, the user does.
      (goblins-run "/scp:buildbox:/src/other")
      (should (equal (nth 3 launched) "/src/other/"))
      (setq launched nil)
      (should (equal (cadr (should-error (goblins-run "/ssh:elsewhere:/src/app")
                                         :type 'user-error))
                     "No Goblins endpoint for elsewhere; add one to goblins-endpoints"))
      (should-error (goblins-run "/ssh:root@buildbox:/src/app") :type 'user-error)
      ;; This buffer's daemon is on another machine than the directory.
      (setq goblins--directory "/ssh:buildbox:/run/goblins")
      (should (equal (cadr (should-error (goblins-run "/src/app") :type 'user-error))
                     (format-message "/src/app/ is not on this server's machine")))
      (should-error (goblins-run "/ssh:elsewhere:/src/app") :type 'user-error)
      (should-error (goblins-run "/goblins:gribble:/workspace/") :type 'user-error)
      (should-not launched))))

;;; Prefix-argument prompts and the project scope.

(defconst goblins-test--launch-configs
  '(:configuration "/here.json" :names ("claude" "shell") :nix nil
    :scopes (:claude "work" :shell :null)
    :allowed_scopes (:claude ("other") :shell nil)
    :launch_options (:claude (:model (:description "Model"
                                      :choices (:opus (:description :null)
                                                :sonnet (:description :null)))
                              :effort (:description :null
                                       :choices (:high (:description :null))))
                     :shell nil))
  "What `goblins configurations' lists, as `goblins--configurations' reads it.")

(defmacro goblins-test--asking (answers &rest body)
  "Run BODY with `goblins-run' answering text prompts from ANSWERS in order.
`prompts' records each prompt and the dev shell question (as `dev-shell'),
`launched' the arguments of `goblins--launch', `project' is the
`goblins-project-scope' `goblins--project-value' gives and `project-dev-shell'
its `goblins-project-dev-shell', which `dev-shell-asked' records as
`goblins--launch-location' got it; `project-reads' counts the reads."
  (declare (indent 1))
  `(let ((goblins-state-directory "/tmp/goblins-test")
         (queue ,answers) (project-reads 0)
         prompts launched project project-dev-shell dev-shell-asked)
     (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
               ((symbol-function 'goblins--configurations)
                (lambda (_) goblins-test--launch-configs))
               ((symbol-function 'goblins--project-values)
                (lambda (_directory variables)
                  (setq project-reads (1+ project-reads))
                  (mapcar (lambda (variable)
                            (cons variable (pcase-exhaustive variable
                                             ('goblins-project-scope project)
                                             ('goblins-project-dev-shell project-dev-shell))))
                          variables)))
               ((symbol-function 'completing-read)
                (lambda (prompt &rest _) (push prompt prompts) (pop queue)))
               ((symbol-function 'read-string)
                (lambda (prompt &rest _) (push prompt prompts) (pop queue)))
               ((symbol-function 'goblins--launch-location)
                (lambda (&optional _nix dev-shell)
                  (push 'dev-shell prompts)
                  (setq dev-shell-asked dev-shell)
                  (cons default-directory nil)))
               ((symbol-function 'goblins--launch)
                (lambda (&rest arguments) (setq launched arguments) 'terminal)))
       ,@body)))

(ert-deftest goblins-run-with-a-prefix-asks-for-everything-in-order ()
  (with-temp-buffer
    (goblins-test--asking '("claude" "other" "snikk" "opus" "" "Plan the work.")
      (should (eq (goblins-run "/src/app" nil '(4)) 'terminal))
      (should (equal (reverse prompts)
                     '("Run goblin: " "Scope: " "Agent name: " "model (Model): " "effort: "
                       "First prompt: " dev-shell)))
      (should (equal launched
                     '("/tmp/goblins-test" "claude" "/here.json" "/src/app/" nil nil
                       (:scope "other" :agent-name "snikk" :options (("model" . "opus"))
                        :prompt "Plan the work.")))))))

(ert-deftest goblins-run-with-a-prefix-and-empty-input-launches-as-without-one ()
  (with-temp-buffer
    (dolist (project-scope '(nil "work"))
      (let (plain asked)
        (goblins-test--asking '("")
          (setq project project-scope)
          (goblins-run "/src/app")
          (should (equal (reverse prompts) '("Run goblin (default claude): " dev-shell)))
          (setq plain launched))
        (goblins-test--asking '("" "" "" "" "" "")
          (setq project project-scope)
          (goblins-run "/src/app" nil '(4))
          (setq asked launched))
        (should (equal asked plain))
        ;; The project scope is still sent; without one, no scope.
        (should (equal (nth 6 plain) (and project-scope (list :scope project-scope))))))))

(ert-deftest goblins-run-checks-scope-and-name-before-launching ()
  (with-temp-buffer
    (goblins-test--asking '("claude" "elsewhere" "" "" "" "")
      (should (equal (cadr (should-error (goblins-run "/src/app" nil '(4)) :type 'user-error))
                     "Scope elsewhere is not allowed for claude; allowed: work, other"))
      (should-not launched))
    (dolist (name '("Snikk" "1snikk" "snikk_2" "a-very-long-name-of-thirty-three3"))
      (goblins-test--asking (list "claude" "" name)
        (should-error (goblins-run "/src/app" nil '(4)) :type 'user-error)
        (should-not launched)))
    ;; A project scope the configuration may not join is refused too.
    (goblins-test--asking '("shell")
      (setq project "work")
      (should (equal (cadr (should-error (goblins-run "/src/app") :type 'user-error))
                     "Scope work is not allowed for shell; allowed: none"))
      (should-not launched))))

(ert-deftest goblins-run-the-project-scope-comes-after-a-typed-one ()
  (with-temp-buffer
    (goblins-test--asking '("claude" "other" "" "" "" "")
      (setq project "work")
      (goblins-run "/src/app" nil '(4))
      (should (equal (plist-get (nth 6 launched) :scope) "other")))
    (goblins-test--asking '("claude")
      (setq project "work")
      (goblins-run "/src/app")
      (should (equal (plist-get (nth 6 launched) :scope) "work")))
    ;; The status buffer belongs to a server: its own launches read no
    ;; project values, while a launch it makes for a directory does.
    (goblins-status-mode)
    (goblins-test--asking '("claude")
      (setq project "work")
      (let ((default-directory "/src/app/")
            (goblins--directory "/tmp/goblins-test"))
        (goblins-run))
      (should-not (nth 6 launched))
      (setq queue '("claude"))
      (let ((goblins--directory "/tmp/goblins-test"))
        (goblins-run "/src/app"))
      (should (equal (plist-get (nth 6 launched) :scope) "work")))))

(ert-deftest goblins-project-values-come-from-the-launch-directory ()
  (let* ((root (file-name-as-directory (make-temp-file "goblins-project" t)))
         (enable-local-variables :all))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name ".dir-locals.el" root)
            (insert "((nil . ((goblins-project-scope . \"work\"))))"))
          ;; From a buffer elsewhere, such as the sidebar.
          (with-temp-buffer
            (setq default-directory temporary-file-directory)
            (should (equal (goblins--project-value root 'goblins-project-scope) "work"))
            (should-not (local-variable-p 'goblins-project-scope))
            (should-not (goblins--project-value temporary-file-directory
                                                'goblins-project-scope))
            ;; A remote directory's are read only with Emacs's own opt-in,
            ;; as for its files: nothing is fetched without it.
            (cl-letf (((symbol-function 'dir-locals-find-file)
                       (lambda (&rest _) (error "Fetched remote dir-locals"))))
              (let ((enable-remote-dir-locals nil))
                (should-not (goblins--project-value "/ssh:buildbox:/src/app/"
                                                    'goblins-project-scope))))))
      (delete-directory root t))))

(ert-deftest goblins-launch-sends-the-chosen-settings-and-the-first-prompt ()
  (should (equal (goblins--launch-parameters "shell" "/m.json" "/src" nil)
                 '(:name "shell" :configuration "/m.json" :cwd "/src" :rows 24 :cols 80)))
  (let ((parameters (goblins--launch-parameters
                     "claude" "/m.json" "/src" "/src"
                     '(:scope "work" :agent-name "snikk"
                       :options (("model" . "opus") ("effort" . "high"))))))
    (should (equal (cl-subseq parameters 0 12)
                   '(:name "claude" :configuration "/m.json" :cwd "/src" :rows 24 :cols 80
                     :dev_shell "/src")))
    (should (equal (plist-get parameters :scope) "work"))
    (should (equal (plist-get parameters :agent_name) "snikk"))
    (let ((options (plist-get parameters :options)))
      (should (equal (gethash "model" options) "opus"))
      (should (equal (gethash "effort" options) "high"))))
  (let (calls)
    (cl-letf (((symbol-function 'goblins--connect)
               (lambda (_) (with-current-buffer (get-buffer-create " *goblins-test-launch*")
                             (setq-local goblins--connection 'connection)
                             (current-buffer))))
              ((symbol-function 'jsonrpc-request)
               (lambda (_connection method params &rest _)
                 (push (cons method params) calls)
                 (and (eq method 'sessions.start)
                      (list :session "s1" :agent_name "snikk"))))
              ((symbol-function 'goblins--open-terminal)
               (lambda (&rest _) 'terminal)))
      (unwind-protect
          (progn
            (should (eq (goblins--launch "/tmp/goblins-test" "claude" "/m.json" "/src" nil nil
                                         '(:prompt "Plan the work."))
                        'terminal))
            (with-current-buffer " *goblins-test-launch*"
              ;; Nothing is sent while it starts, only once it runs.
              (setq goblins--snapshot '(:sessions [(:id "s1" :state "starting")]))
              (goblins--run-launch-waiters)
              (should (equal (mapcar #'car calls) '(sessions.start)))
              (setq goblins--snapshot '(:sessions [(:id "s1" :state "running")]))
              (goblins--run-launch-waiters)
              (should (equal (mapcar #'car (reverse calls)) '(sessions.start messages.send)))
              (should (equal (plist-get (cdar calls) :to) "s1"))
              (should (equal (plist-get (cdar calls) :body) "Plan the work."))
              (should-not goblins--launch-waiters)
              ;; One that fails while starting gets no prompt.
              (setq calls nil goblins--snapshot nil)
              (goblins--launch "/tmp/goblins-test" "claude" "/m.json" "/src" nil nil
                               '(:prompt "Plan the work."))
              (setq goblins--snapshot
                    '(:sessions [(:id "s1" :agent_name "snikk" :state "failed")]))
              (let (said)
                (cl-letf (((symbol-function 'message)
                           (lambda (format &rest arguments)
                             (setq said (apply #'format-message format arguments)))))
                  (goblins--run-launch-waiters))
                (should (string-match-p "snikk failed before running" said)))
              (should (equal (mapcar #'car calls) '(sessions.start)))
              (should-not goblins--launch-waiters))
            ;; Without a prompt nothing is sent or awaited.
            (setq calls nil)
            (goblins--launch "/tmp/goblins-test" "claude" "/m.json" "/src" nil nil)
            (should (equal (mapcar #'car calls) '(sessions.start)))
            (should-not (buffer-local-value 'goblins--launch-waiters
                                            (get-buffer " *goblins-test-launch*")))
            ;; What a box left out is shown once it runs.
            (with-current-buffer " *goblins-test-launch*"
              (setq calls nil goblins--snapshot nil)
              (goblins--launch "/tmp/goblins-test" "claude" "/m.json" "/src" nil nil)
              (setq goblins--snapshot '(:sessions [(:id "s1" :agent_name "snikk" :state "running"
                                                        :detail "left out: Docker")]))
              (let (said)
                (cl-letf (((symbol-function 'message)
                           (lambda (format &rest arguments)
                             (setq said (apply #'format-message format arguments)))))
                  (goblins--run-launch-waiters))
                (should (equal said "Goblin snikk: left out: Docker")))
              (should (equal (mapcar #'car calls) '(sessions.start)))
              (should-not goblins--launch-waiters)))
        (kill-buffer " *goblins-test-launch*")))))

(ert-deftest goblins-a-remote-sidebar-runs-on-its-machine ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one"))
    (goblins-test--launching
      (let (chosen)
        (with-current-buffer source (setq goblins--directory "/ssh:buildbox:/run/goblins"))
        (setq goblins--directory "/ssh:buildbox:/run/goblins")
        (goblins--sidebar-render)
        (cl-letf (((symbol-function 'project-prompt-project-dir) (lambda () chosen)))
          ;; The row holds the daemon's path; the launch is asked about there.
          (goto-char (point-min))
          (re-search-forward "/p/one")
          (should (equal (goblins--sidebar-directory-at-point) "/p/one"))
          (goblins-sidebar-run)
          (should (equal where "/ssh:buildbox:/p/one/"))
          (should (equal (seq-take launched 4)
                         '("/ssh:buildbox:/run/goblins" "plain" "/remote.json" "/p/one/")))
          ;; A chosen project is already an Emacs file name.
          (setq chosen "/ssh:buildbox:/src/api/")
          (goblins-sidebar-run-in-project)
          (should (equal where "/ssh:buildbox:/src/api/"))
          (should (equal (nth 3 launched) "/src/api/"))
          (setq launched nil)
          (dolist (project '("/ssh:elsewhere:/src/api/" "/src/api/"))
            (setq chosen project)
            (should-error (goblins-sidebar-run-in-project) :type 'user-error))
          (should-not launched))))))

(defmacro goblins-test--daemons (&rest body)
  "Run BODY in a sidebar of the daemon \"home\" with goblin session-a in /p/one,
which also lists four endpoints.  buildbox is connected, with bork of raid
crew in /src/api and maggit, who waits for a decision, in /p/one; down has a
status buffer that could not connect; second and big have none.  `remote' and
`down' are those status buffers."
  (declare (indent 0))
  `(goblins-test--sidebar (list (goblins-test--session "session-a" :cwd "/p/one"))
     (let* ((goblins-endpoints '(("second" :state-dir "/tmp/goblins-second")
                                 ("buildbox" :host "buildbox" :state-dir "/run/goblins")
                                 ("big" :host "hans@big.example" :state-dir "/var/lib/goblins")
                                 ("down" :host "down" :state-dir "/run/goblins")))
            (goblins-local-daemon-name "home")
            (remote (generate-new-buffer "*Goblins: /ssh:buildbox:/run/goblins*"))
            (down (generate-new-buffer "*Goblins: /ssh:down:/run/goblins*")))
       (unwind-protect
           (progn
             (with-current-buffer remote
               (goblins-status-mode)
               (setq goblins--directory "/ssh:buildbox:/run/goblins"
                     goblins--instance "daemon-b"
                     goblins--subscription "sub-b"
                     goblins--snapshot
                     (list :instance "daemon-b"
                           :sessions (vector (goblins-test--session
                                              "b-1" :agent_name "bork" :cwd "/src/api"
                                              :raid '(:id "r1" :name "crew"))
                                             (goblins-test--session
                                              "b-2" :agent_name "maggit" :cwd "/p/one"))
                           :permissions (vector (goblins-test--request-in "r9" "b-2" "pending")))))
             (with-current-buffer down
               (goblins-status-mode)
               (setq goblins--directory "/ssh:down:/run/goblins"
                     goblins--notice "Cannot connect: ssh: no route; r to reconnect"))
             (goblins--sidebar-render)
             ,@body)
         (dolist (buffer (list remote down (get-buffer "*Goblins: /tmp/goblins-second*")))
           (when (buffer-live-p buffer)
             (with-current-buffer buffer (setq goblins--connection nil))
             (kill-buffer buffer)))))))

(ert-deftest goblins-detach-chooses-attached-agents-and-terminals-across-daemons ()
  (goblins-test--daemons
    (let (offered calls)
      (with-current-buffer source
        (setq goblins--subscription "sub-a"
              goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session "session-a" :agent_name "same"
                                                       :terminal_attached t)))))
      (with-current-buffer remote
        (setq goblins--snapshot
              (plist-put goblins--snapshot :sessions
                         (vector (goblins-test--session
                                  "b-2" :agent_name "same" :terminal_attached t
                                  :terminals [(:id "t1" :label "shell" :attached t)
                                              (:id "t2" :label "idle" :attached :json-false)])))))
      (cl-letf (((symbol-function 'goblins--host-call)
                 (lambda (src method params) (push (list src method params) calls)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (setq offered (mapcar #'car choices))
                   (substring-no-properties (car (last offered))))))
        ;; Outside the sidebar completion includes both daemons and only attachments.
        (with-temp-buffer (call-interactively #'goblins-detach))
        (should (equal offered '("same: agent @home" "same: agent @buildbox"
                                 "same: shell @buildbox")))
        (should (equal (car calls) (list remote 'terminals.detach
                                        '(:session "b-2" :terminal "t1"))))
        ;; The agent from completion uses sessions.detach on its own daemon.
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (cadr offered))))
          (with-temp-buffer (call-interactively #'goblins-detach)))
        (should (equal (car calls) (list remote 'sessions.detach '(:session "b-2"))))
        ;; A sidebar goblin is used directly, even from M-x, without prompting.
        (goblins--sidebar-render)
        (goto-char (goblins--sidebar-find '(id . "b-2")))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "Unexpected prompt"))))
          (call-interactively #'goblins-detach))
        (should (equal (car calls) (list remote 'sessions.detach '(:session "b-2"))))
        ;; Duplicate daemon names still give each attachment a distinct choice.
        (let ((goblins-local-daemon-name "buildbox"))
          (with-temp-buffer (call-interactively #'goblins-detach))
          (should (equal offered '("same: agent @buildbox" "same: agent @buildbox <2>"
                                   "same: shell @buildbox"))))
        ;; A dropped subscription excludes the daemon's stale attachments.
        (with-current-buffer remote (setq goblins--subscription nil))
        (with-temp-buffer (call-interactively #'goblins-detach))
        (should (equal offered '("same: agent @home")))))))

(ert-deftest goblins-sidebar-lists-every-daemon-under-its-heading ()
  (goblins-test--daemons
    ;; Your own daemon first, then the connected ones, then the rest, each in
    ;; the order of `goblins-endpoints'.
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⌂ home !1\n"
                           "  ▾ /p/one/ !1\n"
                           "    › session-a\n"
                           "      ! hello (package)\n"
                           "\n▾ ⇄ buildbox !1\n"
                           "  ▾ ⚔ crew · /src/api/\n"
                           "    › bork\n"
                           "\n  ▾ /p/one/ !1\n"
                           "    › maggit\n"
                           "      ! hello (package)\n"
                           "\n▸ ⌂ second · not connected\n"
                           "▸ ⇄ big · not connected\n"
                           "▾ ⇄ down ✖ not running\n"
                           "  Cannot connect: ssh: no route; g to reconnect\n")))
    ;; The same directory in two daemons folds apart, and a daemon folds whole.
    (goto-char (point-min))
    (goblins-sidebar-next)
    (goblins-sidebar-fold)
    (should (string-match-p "\\`▾ ⌂ home !1\n  ▸ /p/one/ !1\n▾ ⇄ buildbox !1\n  ▾ ⚔ crew · /src/api/\n    › bork\n\n  ▾ /p/one/ !1\n    › maggit\n"
                            (goblins-test--sidebar-plain)))
    (goblins-sidebar-fold)
    (re-search-forward "buildbox")
    (goblins-sidebar-fold)
    (should (string-match-p "› session-a\n.*\n\n▸ ⇄ buildbox !1\n▸ ⌂ second"
                            (goblins-test--sidebar-plain)))
    ;; No view folds a daemon; it stays as you left it.
    (goblins-sidebar-fold)
    (goblins-sidebar-cycle)
    (goblins-sidebar-cycle)
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⌂ home !1\n  ▸ /p/one/ !1\n"
                           "▾ ⇄ buildbox !1\n  ▸ ⚔ crew · /src/api/\n  ▸ /p/one/ !1\n"
                           "▸ ⌂ second · not connected\n▸ ⇄ big · not connected\n"
                           "▾ ⇄ down ✖ not running\n  Cannot connect: ssh: no route; g to reconnect\n")))
    ;; A daemon that connects moves up, and one that drops moves down.
    (with-current-buffer down
      (setq goblins--subscription "sub-d"
            goblins--snapshot (list :instance "daemon-d" :sessions [] :permissions []))
      (run-hooks 'goblins-snapshot-hook))
    (with-current-buffer remote
      (setq goblins--snapshot nil goblins--subscription nil goblins--notice "Disconnected; r to reconnect")
      (run-hooks 'goblins-snapshot-hook))
    (should (equal (goblins-test--sidebar-plain)
                   (concat "▾ ⌂ home !1\n  ▸ /p/one/ !1\n"
                           "▾ ⇄ down\n  No running goblins\n"
                           "\n▸ ⌂ second · not connected\n"
                           "▾ ⇄ buildbox ✖ not running\n  Disconnected; g to reconnect\n"
                           "\n▸ ⇄ big · not connected\n")))
    ;; An endpoint for your own daemon alone still gives it its heading.
    (let ((goblins-endpoints '(("mine" :state-dir "/tmp/goblins-test"))))
      (goblins--sidebar-render)
      (should (equal (goblins-test--sidebar-plain) "▾ ⌂ mine !1\n  ▸ /p/one/ !1\n")))
    ;; Without endpoints the sidebar is as it was.
    (let ((goblins-endpoints nil))
      (goblins--sidebar-render)
      (should (equal (goblins-test--sidebar-plain) "▸ /p/one/ !1\n")))))

(ert-deftest goblins-sidebar-keys-act-on-the-daemon-of-their-line ()
  (goblins-test--daemons
    (let (refreshed shown)
      (cl-letf (((symbol-function 'goblins-refresh)
                 (lambda () (push goblins--directory refreshed)))
                ((symbol-function 'goblins--display-main)
                 (lambda (buffer) (setq shown buffer))))
        ;; A goblin belongs to the daemon it is listed under.
        (goto-char (point-min))
        (re-search-forward "session-a")
        (should (equal (goblins--sidebar-goblin-at-point) (cons source "session-a")))
        (re-search-forward "maggit")
        (should (equal (goblins--sidebar-goblin-at-point) (cons remote "b-2")))
        (goblins-sidebar-refresh)
        (should (equal refreshed '("/ssh:buildbox:/run/goblins")))
        ;; RET on a connected daemon shows its status buffer.
        (re-search-backward "buildbox")
        (goblins-sidebar-dwim)
        (should (eq shown remote))
        (should (equal refreshed '("/ssh:buildbox:/run/goblins")))
        ;; On one that is not connected it connects, as the command does.
        (setq refreshed nil shown nil)
        (re-search-forward "second")
        (goblins-sidebar-dwim)
        (should (equal refreshed '("/tmp/goblins-second")))
        (should-not shown)
        (should (get-buffer "*Goblins: /tmp/goblins-second*"))
        (should (string-match-p "^▾ ⌂ second ✖ not running$" (goblins-test--sidebar-plain)))
        (setq refreshed nil)
        (should (equal (buffer-name (goblins-remote-connect "big"))
                       "*Goblins: /ssh:hans@big.example:/var/lib/goblins*"))
        (should (equal refreshed '("/ssh:hans@big.example:/var/lib/goblins")))
        (kill-buffer "*Goblins: /ssh:hans@big.example:/var/lib/goblins*")
        (should-error (goblins-remote-connect "nowhere") :type 'user-error)))
    ;; Moving to who waits, and through the goblins, crosses daemons.
    (goto-char (point-min))
    (re-search-forward "session-a")
    (beginning-of-line)
    (goblins-sidebar-next-pending)
    (should (equal (get-text-property (point) 'goblins-id) "b-2"))
    (goblins-sidebar-next-pending)
    (should (equal (get-text-property (point) 'goblins-id) "session-a"))
    (should (equal (goblins--sidebar-order source) '("session-a" "b-1" "b-2")))
    (should (eq (goblins--sidebar-source-of source "b-1") remote))
    ;; A folded daemon opens for the goblin shown in it.
    (re-search-forward "buildbox")
    (goblins-sidebar-fold)
    (should-not (goblins--sidebar-find '(id . "b-1")))
    (goblins--sidebar-reveal remote "b-1" (current-buffer))
    (should (equal (get-text-property (point) 'goblins-id) "b-1"))
    ;; Your own daemon too; folding it leaves point on its heading.
    (goto-char (goblins--sidebar-find '(id . "session-a")))
    (goblins--sidebar-toggle '(daemon nil))
    (goblins--sidebar-render)
    (should (equal (get-text-property (point) 'goblins-daemon-heading) "/tmp/goblins-test"))
    (should-not (goblins--sidebar-find '(id . "session-a")))
    (goblins--sidebar-reveal source "session-a" (current-buffer))
    (should (equal (get-text-property (point) 'goblins-id) "session-a"))
    ;; A raid for the goblin shown beside the sidebar is made in that goblin's
    ;; daemon, whatever line point is on.
    (let ((terminal (generate-new-buffer " *goblins test shown*")))
      (unwind-protect
          (cl-letf (((symbol-function 'goblins--main-window) #'selected-window)
                    ((symbol-function 'window-buffer) (lambda (&rest _) terminal)))
            (with-current-buffer terminal
              (setq-local goblins--session-key
                          '("/ssh:buildbox:/run/goblins" "daemon-b" "b-2")))
            (goto-char (point-min))
            (should (equal (goblins--raid-context) (cons remote "b-2"))))
        (kill-buffer terminal)))))

(ert-deftest goblins-requests-lists-the-requests-of-every-connected-daemon ()
  (goblins-test--daemons
    (let (offered annotations shown decided)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let ((choices (goblins-test--choices table))
                         (annotate (completion-metadata-get
                                    (completion-metadata "" table nil) 'annotation-function)))
                     (setq offered (mapcar #'substring-no-properties choices)
                           annotations (mapcar annotate choices))
                     ;; As a completion UI hands it back: without properties.
                     (substring-no-properties (car (last choices))))))
                ((symbol-function 'goblins--decide-record)
                 (lambda (record approved &optional _shown)
                   (setq decided (list goblins--directory (plist-get record :id) approved))))
                ((symbol-function 'goblins--display-main) (lambda (b) (setq shown b))))
        ;; Each request names its daemon; one that is not connected has none.
        (with-current-buffer source (setq goblins--subscription "sub-a"))
        (call-interactively #'goblins-requests)
        (should (equal offered '("session-a: hello @home" "maggit: hello @buildbox")))
        (should (cl-every #'stringp annotations))
        (with-current-buffer shown
          (should (eq goblins--view-source remote))
          (should (equal goblins--view-session "b-2")))
        ;; The decision goes to the daemon the request is from.
        (call-interactively #'goblins-request-accept)
        (should (equal decided '("/ssh:buildbox:/run/goblins" "r9" t)))
        ;; Two daemons that go by one name, with requests that read alike.
        (with-current-buffer remote
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vector (goblins-test--session "b-2" :agent_name "session-a")))))
        (let ((goblins-local-daemon-name "buildbox"))
          (call-interactively #'goblins-request-deny)
          (should (equal offered '("session-a: hello @buildbox" "session-a: hello @buildbox <2>")))
          (should (equal decided '("/ssh:buildbox:/run/goblins" "r9" nil))))
        ;; A daemon whose connection dropped offers nothing to decide.
        (with-current-buffer remote (setq goblins--subscription nil))
        (call-interactively #'goblins-request-deny)
        (should (equal offered '("session-a: hello")))
        (should (equal decided '("/tmp/goblins-test" "a" nil)))))))

(ert-deftest goblins-sidebar-runs-a-goblin-on-the-daemon-of-its-line ()
  (goblins-test--daemons
    (goblins-test--launching
      (let ((goblins-endpoints '(("buildbox" :host "buildbox" :state-dir "/run/goblins")))
            asked)
        (goblins--sidebar-render)
        (cl-letf (((symbol-function 'read-directory-name)
                   (lambda (_prompt directory &rest _)
                     (setq asked directory)
                     "/ssh:buildbox:/src/new/")))
          ;; On a goblin: its directory, on its daemon's machine.
          (goto-char (point-min))
          (re-search-forward "bork")
          (goblins-sidebar-run)
          (should (equal where "/ssh:buildbox:/src/api/"))
          (should (equal (seq-take launched 4)
                         '("/ssh:buildbox:/run/goblins" "plain" "/remote.json" "/src/api/")))
          (should-not asked)
          ;; On the daemon's heading: a directory you choose there.
          (re-search-backward "buildbox")
          (goblins-sidebar-run)
          (should (equal asked "/ssh:buildbox:~/"))
          (should (equal (seq-take launched 4)
                         '("/ssh:buildbox:/run/goblins" "plain" "/remote.json" "/src/new/")))
          ;; The same directory under your own daemon stays here.
          (goto-char (point-min))
          (re-search-forward "session-a")
          (goblins-sidebar-run)
          (should (equal (seq-take launched 4)
                         '("/tmp/goblins-test" "plain" "/here.json" "/p/one/"))))))))

(ert-deftest goblins-a-pin-from-the-daemon-gets-its-status-buffers-key ()
  (let ((goblins--pins (make-hash-table :test #'equal))
        (status (generate-new-buffer " *goblins test status*")))
    (unwind-protect
        (progn
          (with-current-buffer status
            (goblins-status-mode)
            (setq goblins--directory "/ssh:buildbox:/run/goblins" goblins--instance "inst-b"))
          ;; The daemon names its own state directory.
          (should (equal (goblins-pin-host "gribble" "/run/goblins" "inst-b" "inst-b-s1")
                         "gribble"))
          (should (equal (goblins-pin "gribble")
                         '("/ssh:buildbox:/run/goblins" "inst-b" "inst-b-s1")))
          ;; Emacs pins the same goblin by the key: the same pin.
          (should (equal (goblins--pin-or-id "gribble" "/ssh:buildbox:/run/goblins"
                                             "inst-b" "inst-b-s1")
                         "gribble"))
          ;; A daemon without a status buffer keeps what it said.
          (goblins-pin-host "zorg" "/run/other" "inst-c" "inst-c-s1")
          (should (equal (goblins-pin "zorg") '("/run/other" "inst-c" "inst-c-s1"))))
      (kill-buffer status))))

(ert-deftest goblins-tramp-reaches-a-remote-daemons-goblin-through-the-cli ()
  (let* ((goblins-endpoints '(("big" :host "hans@big.example" :state-dir "/var/lib/goblins"
                               :program "/opt/bin/goblins")))
         (goblins--pins (make-hash-table :test #'equal))
         (vec (tramp-dissect-file-name "/goblins:gribble:/tmp/"))
         (tramp-current-connection (list vec))
         (default-directory "/goblins:gribble:/tmp/")
         (exec '("exec" "--tty=auto" "--instance" "inst" "--session" "sess" "gribble"
                 "--" "/bin/sh"))
         (login (lambda (directory)
                  (puthash "gribble" (list directory "inst" "sess") goblins--pins)
                  (with-temp-buffer
                    (setq-local tramp-extra-expand-args
                                (alist-get 'tramp-extra-expand-args
                                           goblins-tramp-connection-local-variables))
                    (let ((buffer (current-buffer)))
                      (cl-letf (((symbol-function 'tramp-get-connection-buffer)
                                 (lambda (&rest _) buffer)))
                        (tramp-expand-args vec 'tramp-login-args nil
                                           ?h "gribble" ?l "/bin/sh"))))))
         calls)
    ;; The login command: today's for a daemon here, through ssh otherwise.
    (should (equal (funcall login "/run/goblins")
                   (append '("--state-dir" "/run/goblins") exec)))
    (should (equal (funcall login "/ssh:buildbox:/run/goblins")
                   (append '("--host" "buildbox" "--state-dir" "/run/goblins") exec)))
    (should (equal (funcall login "/ssh:hans@big.example:/var/lib/goblins")
                   (append '("--host" "hans@big.example" "--remote-program" "/opt/bin/goblins"
                             "--state-dir" "/var/lib/goblins")
                           exec)))
    ;; One command, the same way.
    (cl-letf (((symbol-function 'goblins-tramp--process-environment) (lambda (_) nil))
              ((symbol-function 'goblins-tramp--program) (lambda () "/cli"))
              ((symbol-function 'call-process) (lambda (&rest args) (push args calls) 0)))
      (goblins-tramp--process-file #'ignore "true")
      (should (equal (car calls)
                     '("/cli" nil nil nil "--host" "hans@big.example"
                       "--remote-program" "/opt/bin/goblins" "--state-dir" "/var/lib/goblins"
                       "exec" "--instance" "inst" "--session" "sess" "--workdir" "/tmp/"
                       "gribble" "--" "true"))))))

(ert-deftest goblins-terminals-of-a-remote-daemon-attach-through-the-cli ()
  (goblins-test--sidebar (list (goblins-test--session "session-a" :agent_name "gribble"
                                                      :cwd "/src/app" :selected_directory nil))
    (let ((goblins--pins (make-hash-table :test #'equal))
          (key "/ssh:buildbox:/run/goblins")
          execs buffers)
      (with-current-buffer source (setq goblins--directory key))
      (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                ((symbol-function 'goblins--render-status-buffers) #'ignore)
                ((symbol-function 'ghostel-exec)
                 (lambda (buffer _program args &rest _)
                   ;; Never started from a remote directory: Ghostel would
                   ;; run the client through TRAMP.
                   (push (cons (buffer-local-value 'default-directory buffer) args) execs))))
        (unwind-protect
            (let ((session (goblins--snapshot-session
                            (buffer-local-value 'goblins--snapshot source) "session-a"))
                  (home (expand-file-name "~/")))
              ;; The agent's terminal, which then works in the goblin's directory there.
              (push (goblins--attach source "session-a" #'ignore) buffers)
              (should (equal (car execs)
                             (list home "--host" "buildbox" "--state-dir" "/run/goblins"
                                   "attach" "session-a" "--instance" "daemon-a")))
              (with-current-buffer (car buffers)
                (should (equal default-directory "/ssh:buildbox:/src/app/"))
                (should (equal goblins--directory key))
                ;; A snapshot keeps it there.
                (setq-local ghostel-identity '((kind . goblins) (session . "session-a")
                                               (instance . "daemon-a")))
                (with-current-buffer source (goblins--follow-worktrees))
                (should (equal default-directory "/ssh:buildbox:/src/app/"))
                (should (equal (goblins--agent-directory) "/ssh:buildbox:/src/app/"))
                ;; The server sends an absolute path on its own machine.
                (setf (plist-get session :selected_directory) '(:path "/trees/app/fix" :label "fix"))
                (with-current-buffer source (goblins--follow-worktrees))
                (should (equal default-directory "/ssh:buildbox:/trees/app/fix/"))
                (should (equal (goblins--agent-directory) default-directory))
                ;; A linked launch can select the main checkout without a branch label.
                (setf (plist-get session :cwd) "/trees/app/fix"
                      (plist-get session :selected_directory) '(:path "/src/app" :label nil))
                (with-current-buffer source (goblins--follow-worktrees))
                (should-not (goblins--session-worktree session))
                (should (equal default-directory "/ssh:buildbox:/src/app/"))
                (should (equal (goblins--agent-directory) default-directory)))
              ;; A shell and a terminal inside the goblin.
              (push (goblins-tramp--exec-shell source session #'ignore) buffers)
              (should (equal (seq-take (car execs) 6)
                             (list home "--host" "buildbox" "--state-dir" "/run/goblins" "exec")))
              (push (goblins-tramp--attach-terminal
                     source session (goblins-test--terminal-record "t1" "app" "host") #'ignore)
                    buffers)
              (should (equal (car execs)
                             (list home "--host" "buildbox" "--state-dir" "/run/goblins"
                                   "terminal" "attach" "session-a" "t1"))))
          (mapc #'kill-buffer buffers))))))

(ert-deftest goblins-configuration-discovery-uses-connected-server-and-limits-fallback ()
  (with-temp-buffer
    (setq-local goblins--features '("configurations-list")
                goblins--connection 'connected)
    (let ((reply '(:configuration "/generation" :targets
                    [(:name "plain" :description "Plain" :nix :json-false
                      :scope "work" :allowed_scopes ["other"]
                      :options (:model (:choices (:fast (:description "Quick")))))
                     (:name "shell" :description "" :nix t :scope nil :allowed_scopes [] :options nil)]))
          code calls)
      (cl-letf (((symbol-function 'goblins--connect) (lambda (_) (current-buffer)))
                ((symbol-function 'goblins--cli-configurations) (lambda (_) (push 'cli calls) 'legacy))
                ((symbol-function 'goblins--rpc-sync)
                 (lambda (connection method params &rest _)
                   (should (eq connection 'connected))
                   (should (hash-table-empty-p params))
                   (push method calls)
                   (when code
                     (signal 'jsonrpc-error `("error" (jsonrpc-error-code . ,code)
                                              (jsonrpc-error-message . "broken manifest"))))
                   reply)))
        (let ((configs (goblins--configurations "/daemon")))
          (should (equal (plist-get configs :configuration) "/generation"))
          (should (equal (plist-get configs :names) '("plain" "shell")))
          (should (equal (plist-get configs :nix) '("shell")))
          (should (equal (goblins--permitted-scopes configs "plain") '("work" "other")))
          (should (equal (goblins--configuration-field configs :launch_options "plain")
                         '(:model (:choices (:fast (:description "Quick")))))))
        (setq code -32009)
        (should (equal (cadr (should-error (goblins--configurations "/daemon") :type 'user-error))
                       "broken manifest"))
        (should (equal calls '(configurations.list configurations.list)))
        (setq code -32601)
        (should (eq (goblins--configurations "/daemon") 'legacy))
        (setq goblins--features nil)
        (should (eq (goblins--configurations "/daemon") 'legacy))
        (should (equal calls '(cli cli configurations.list configurations.list configurations.list)))))))

(ert-deftest goblins-a-remote-daemons-configurations-and-manifest-stay-on-its-machine ()
  (let ((goblins-executable "/cli") calls)
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest args)
                 (should (equal default-directory (expand-file-name "~/")))
                 (push args calls)
                 (insert "{\"configuration\":\"/nix/store/x-config.json\",\"names\":[\"plain\"]}")
                 0)))
      (let ((default-directory "/ssh:buildbox:/src/app/"))
        (should (equal (goblins--cli-configurations "/ssh:buildbox:/run/goblins")
                       '(:configuration "/nix/store/x-config.json" :names ("plain")))))
      (should (equal (car calls)
                     '("/cli" nil t nil "--host" "buildbox" "--state-dir" "/run/goblins"
                       "configurations")))))
  ;; Rendering never connects: without the daemon's report, the icon of a
  ;; goblin there is unknown until TRAMP has a connection, and is then read
  ;; from that machine.
  (goblins-test--manifest file "{\"goblins\":{\"goblins-claude\":{\"integration\":\"claude\"}}}"
    (let ((session (list :configuration file :name "goblins-claude")) read)
      (with-temp-buffer
        (setq goblins--directory "/ssh:buildbox:/run/goblins")
        (cl-letf (((symbol-function 'goblins--read-integration)
                   (lambda (path _name) (push path read) "claude")))
          (should-not (goblins--session-integration session))
          (should-not read)
          (should (zerop (hash-table-count goblins--integrations)))
          ;; The daemon reports it once the goblin has started: no read.
          (should (equal (goblins--session-integration
                          (append '(:integration "codex") session))
                         "codex"))
          (should-not read))
        (let ((goblins--file-prefix-override ""))
          ;; A read that fails, as when the link drops, is tried again.
          (cl-letf (((symbol-function 'insert-file-contents)
                     (lambda (&rest _) (signal 'file-error '("Link dropped")))))
            (should-not (goblins--session-integration session)))
          (should (zerop (hash-table-count goblins--integrations)))
          (should (equal (goblins--session-integration session) "claude")))
        ;; Kept apart from a daemon here with the same store path.
        (setq goblins--directory "/tmp/goblins-test")
        (with-temp-file file (insert "{}"))
        (should-not (goblins--session-integration session))))))

(ert-deftest goblins-an-endpoint-has-a-key-or-says-what-is-wrong ()
  (should (equal (goblins--endpoint-key '("scratch" :state-dir "/run/goblins-dev/state/"))
                 "/run/goblins-dev/state"))
  ;; A daemon on this machine stays one, whatever buffer asks.
  (let ((default-directory "/ssh:elsewhere:/src/"))
    (should (equal (goblins--endpoint-key '("scratch" :state-dir "state"))
                   (expand-file-name "state" "~/"))))
  (should (equal (goblins--endpoint-key '("buildbox" :host "buildbox" :state-dir "/run/g/"))
                 "/ssh:buildbox:/run/g"))
  (should (equal (goblins--endpoint-key '("big" :host "hans@big.example" :state-dir "/var/g"))
                 "/ssh:hans@big.example:/var/g"))
  (dolist (entry '(("bad" :host "buildbox")
                   ("bad" :host "buildbox" :state-dir "state")
                   ("bad" :host "buildbox" :state-dir "~/state")
                   ("bad" :host "box:22" :state-dir "/run/g")
                   ("bad" :host "a/b" :state-dir "/run/g")
                   ("bad" :host "a b" :state-dir "/run/g")
                   ("bad" :host "" :state-dir "/run/g")))
    (should (string-match-p "endpoint bad"
                            (cadr (should-error (goblins--endpoint-key entry)
                                                :type 'user-error)))))
  ;; A broken entry does not get in the way of the others.
  (let ((goblins-endpoints '(("bad" :host "buildbox")
                             ("good" :host "buildbox" :state-dir "/run/g" :program "/p"))))
    (should (equal (car (goblins--endpoint "/ssh:buildbox:/run/g")) "good"))
    (should-not (goblins--endpoint "/run/g"))))

(ert-deftest goblins-a-remote-directory-chooses-the-endpoint-on-its-machine ()
  (let ((goblins-state-directory "/run/local-goblins")
        (goblins-endpoints '(("scratch" :state-dir "/run/goblins-dev")
                             ("big" :host "hans@big.example" :state-dir "/var/lib/goblins")
                             ("buildbox" :host "buildbox" :state-dir "/run/user/1000/goblins")
                             ("second" :host "buildbox" :state-dir "/run/second"))))
    (with-temp-buffer
      ;; The first endpoint on that machine, whatever the TRAMP method.
      (dolist (directory '("/ssh:buildbox:/src/project/" "/scp:buildbox:/src/project/"))
        (let ((default-directory directory))
          (should (equal (goblins--resolve-directory) "/ssh:buildbox:/run/user/1000/goblins"))))
      (let ((default-directory "/ssh:hans@big.example:/src/"))
        (should (equal (goblins--resolve-directory) "/ssh:hans@big.example:/var/lib/goblins")))
      ;; Another user, another machine, a goblin's files and a local
      ;; directory all mean the configured daemon.
      (dolist (directory '("/ssh:eve@big.example:/src/" "/ssh:big.example:/src/"
                           "/ssh:elsewhere:/src/" "/goblins:gribble:/workspace/" "/tmp/"))
        (let ((default-directory directory))
          (should (equal (goblins--resolve-directory) "/run/local-goblins"))))
      ;; An argument and the buffer's own daemon come first.
      (let ((default-directory "/ssh:buildbox:/src/"))
        (should (equal (goblins--resolve-directory "/ssh:buildbox:/run/second/")
                       "/ssh:buildbox:/run/second"))
        (setq goblins--directory "/run/mine")
        (should (equal (goblins--resolve-directory) "/run/mine"))))))

(ert-deftest goblins-choosing-a-daemon-takes-an-endpoint-name-or-a-directory ()
  (let ((goblins-state-directory "/run/local-goblins")
        (goblins-endpoints '(("buildbox" :host "buildbox" :state-dir "/run/g")))
        asked)
    (with-temp-buffer
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest arguments)
                   (should (equal collection '("buildbox")))
                   ;; The daemon in use is the default.
                   (should (equal (car (last arguments)) "/run/local-goblins"))
                   asked)))
        (setq asked "buildbox")
        (should (equal (goblins--read-daemon "Goblins daemon") "/ssh:buildbox:/run/g"))
        (setq asked "/run/other/")
        (should (equal (goblins--read-daemon "Goblins daemon") "/run/other/"))
        (should (equal (goblins--resolve-directory (goblins--read-daemon "Goblins daemon"))
                       "/run/other"))
        ;; A relative directory is one on this machine, also from a buffer
        ;; on another.
        (setq asked "state")
        (let ((default-directory "/tmp/"))
          (should (equal (goblins--read-daemon "Goblins daemon") "/tmp/state")))
        (let ((default-directory "/ssh:elsewhere:/src/"))
          (should (equal (goblins--read-daemon "Goblins daemon")
                         (expand-file-name "state" "~/")))))
      ;; Empty input gives the default, which may be a remote daemon's key.
      (setq goblins--directory "/ssh:buildbox:/run/g")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest arguments) (car (last arguments)))))
        (should (equal (goblins--read-daemon "Goblins daemon") "/ssh:buildbox:/run/g"))))))

(ert-deftest goblins-a-remote-daemon-is-reached-through-the-cli-and-given-more-time ()
  (let ((goblins-executable "/cli")
        (goblins-endpoints '(("big" :host "hans@big.example" :state-dir "/var/g" :program "/p")))
        commands)
    (with-temp-buffer
      (setq goblins--directory "/ssh:hans@big.example:/var/g"
            default-directory "/ssh:hans@big.example:/src/")
      (should (= (goblins--wait-seconds) 15))
      (cl-letf (((symbol-function 'goblins--ensure-status-buffer) #'ignore)
                ((symbol-function 'goblins--render) #'ignore)
                ((symbol-function 'make-process)
                 (lambda (&rest arguments)
                   ;; The local CLI, not one started through TRAMP.
                   (should-not (file-remote-p default-directory))
                   (push (plist-get arguments :command) commands)
                   nil))
                ((symbol-function 'call-process)
                 (lambda (program _in _out _display &rest arguments)
                   (should-not (file-remote-p default-directory))
                   (push (cons program arguments) commands)
                   (insert "[]")
                   0))
                (goblins--rpc-lanes (make-hash-table :test #'eq))
                ((symbol-function 'jsonrpc-async-request)
                 (lambda (_connection _method _params &rest arguments)
                   (push (plist-get arguments :timeout) commands))))
        (goblins--server-command "start")
        (goblins-tramp--cli goblins--directory "list")
        (goblins--request 'initialize '(:api 1) #'ignore))
      (should (equal (reverse commands)
                     '(("/cli" "--host" "hans@big.example" "--remote-program" "/p"
                        "--state-dir" "/var/g" "server" "start")
                       ("/cli" "--host" "hans@big.example" "--remote-program" "/p"
                        "--state-dir" "/var/g" "list")
                       15)))
      (setq goblins--directory "/run/goblins" goblins--server-process nil)
      (should (= (goblins--wait-seconds) 3)))))

(ert-deftest goblins-an-unsupported-api-version-is-an-incompatible-daemon ()
  (dolist (case '((initialize -32002 "Incompatible Goblins daemon")
                  (initialize -32000 "RPC error: unsupported API version")
                  (state.subscribe -32002 "RPC error: unsupported API version")))
    (with-temp-buffer
      (setq goblins--directory "/tmp/goblins-unit" goblins--connection 'connection)
      (let (failure)
        (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                  ((symbol-function 'jsonrpc-async-request)
                   (lambda (_connection _method _params &rest arguments)
                     (funcall (plist-get arguments :error-fn)
                              (list :code (nth 1 case)
                                    :message "unsupported API version"))))
                  ((symbol-function 'jsonrpc-running-p) (lambda (_connection) t))
                  ((symbol-function 'goblins--fail) (lambda (text) (setq failure text))))
          (goblins--request (car case) '(:api 1) #'ignore))
        (should (equal failure (nth 2 case)))))))

(defun goblins-test-status-live ()
  "Use one daemon and Emacs for activity, a message thread, decisions and resume."
  ;; Connecting runs the CLI, so every part needs the one under test.
  (let ((goblins-executable (or (getenv "GOBLINS_APP") goblins-executable)))
    (ert-info ("activity in overview, sidebar and details") (goblins-test-activity-live))
    (ert-info ("read messages and observe a reply without a snapshot") (goblins-test-messages-live))
    (ert-info ("accept, deny, reconnect and close") (goblins-test-live))
    (ert-info ("choose and resume a recorded conversation") (goblins-test-resume-live))))

;;; Ports

(defconst goblins-test--port-sessions
  [(:id "s1" :agent_name "moggle" :name "claude" :state "running" :scope "work"
    :initial_packages [] :packages []
    :ports [(:direction "forward" :host_address "127.0.0.1" :host_port 41873
             :goblin_port 9229 :spec "0:9229" :source "host")])
   (:id "s2" :agent_name "snaggle" :name "codex" :state "running" :scope "work"
    :initial_packages [] :packages [] :ports [])
   (:id "s3" :agent_name "brindle" :name "claude" :state "running"
    :initial_packages [] :packages []
    :ports [(:direction "forward" :host_address "127.0.0.1" :host_port 9000
             :goblin_port 9000 :spec "9000" :source "approved")])]
  "Goblins moggle and snaggle in scope work, and brindle alone.")

(defconst goblins-test--port-scopes
  [(:name "work"
    :ports [(:direction "forward" :host_address "127.0.0.1" :host_port 5173
             :goblin_port 5173 :spec "5173" :source "configuration")
            (:direction "forward" :host_address "0.0.0.0" :host_port 8080
             :goblin_port 3000 :spec "0.0.0.0:8080:3000" :source "configuration")])])

(defun goblins-test--port-request (id session spec)
  (list :id id :session session :approval (concat "approval-" id) :agent_name session
        :kind "port" :package spec :reason "Preview the docs" :state "pending"))

(defun goblins-test--port-snapshot (&rest requests)
  (list :instance "daemon-a" :sessions goblins-test--port-sessions
        :scopes goblins-test--port-scopes :permissions (vconcat requests)))

(defconst goblins-test--port-listing
  (list :mappings []
        :listeners [(:address "127.0.0.1" :port 5173 :pid 41 :program "node" :agent_name "moggle")
                    (:address "127.0.0.1" :port 9229 :pid 41 :program "node" :agent_name "moggle")
                    (:address "127.0.0.1" :port 8000 :pid 88 :program "python3" :agent_name "snaggle")
                    (:address "0.0.0.0" :port 5432 :pid nil :program nil :agent_name nil)]
        :omitted 0))

(defmacro goblins-test--ports (requests &rest body)
  "Run BODY with `source', a connected status buffer holding the port goblins
and REQUESTS, `calls', the host calls made, newest first, and `scans', the
targets whose listeners were read, newest first; a read answers at once."
  (declare (indent 1))
  `(let ((source (generate-new-buffer " *goblins test source*"))
         (goblins-ports-refresh-interval nil)
         calls scans)
     (unwind-protect
         (progn
           (with-current-buffer source
             (goblins-status-mode)
             (setq goblins--directory "/tmp/goblins-test" goblins--instance "daemon-a"
                   goblins--connection 'test goblins--subscription "subscription-a"
                   goblins--decisions (make-hash-table :test #'equal)
                   goblins--snapshot (apply #'goblins-test--port-snapshot ,requests)))
           (cl-letf (((symbol-function 'goblins--ports-scan-start)
                      (lambda (_source target callback)
                        (push target scans)
                        (funcall callback goblins-test--port-listing)
                        nil))
                     ((symbol-function 'goblins--host-call)
                      (lambda (_source method params)
                        (push (list method params) calls)
                        (pcase method
                          ('ports.forward
                           (list :mappings
                                 (vector (list :direction "forward" :host_address "127.0.0.1"
                                               :host_port 8000 :goblin_port 8000 :spec "8000"
                                               :source "host"))))
                          ('ports.reverse
                           (list :mappings
                                 (vector (list :direction "reverse" :host_address "127.0.0.1"
                                               :host_port 15432 :goblin_port 5432 :spec "15432:5432"
                                               :source "host" :ipv4_only t))))
                          (_ (list :mappings []))))))
             ,@body))
       (dolist (b (buffer-list))
         (when (string-prefix-p "*Goblins ports" (buffer-name b)) (kill-buffer b)))
       (with-current-buffer source (setq goblins--connection nil))
       (kill-buffer source))))

(ert-deftest goblins-port-labels-urls-and-requests ()
  (let ((snapshot (goblins-test--port-snapshot)))
    (should (equal (goblins--port-label '(:host_address "127.0.0.1" :host_port 5173 :goblin_port 5173))
                   "5173"))
    (should (equal (goblins--port-label '(:host_address "127.0.0.1" :host_port 41873 :goblin_port 9229))
                   "41873 → 9229"))
    (should (equal (goblins--port-label '(:host_address "0.0.0.0" :host_port 8080 :goblin_port 3000))
                   "0.0.0.0:8080 → 3000 ⚠"))
    (should (equal (goblins--port-label '(:host_address "::1" :host_port 80 :goblin_port 3000) t)
                   "[::1]:80→3000"))
    (should (equal (goblins--port-url '(:host_address "0.0.0.0" :host_port 8080)) "http://127.0.0.1:8080/"))
    (should (equal (goblins--port-url '(:host_address "::" :host_port 8080)) "http://[::1]:8080/"))
    ;; A request's sides come from its preview, else its spec.
    (should (equal (goblins--port-request-sides '(:package "8000")) '("127.0.0.1" 8000 8000)))
    (should (equal (goblins--port-request-sides '(:package "18000:8000/tcp")) '("127.0.0.1" 18000 8000)))
    (should (equal (goblins--port-request-sides
                    '(:package "x" :preview (:host_address "127.0.0.1" :host_port 0 :goblin_port 3)))
                   '("127.0.0.1" 0 3)))
    ;; Every forward of the server: the goblins', then the scopes'.
    (should (equal (mapcar (lambda (m) (list (plist-get m :host_port) (goblins--port-tag m)
                                             (goblins--port-holder m)))
                           (goblins--snapshot-forwards snapshot))
                   '((41873 "host" "moggle") (9000 "req" "brindle")
                     (5173 "scope" "scope work") (8080 "scope" "scope work"))))
    ;; A wildcard bind holds the port on loopback too; any free port never collides.
    (should (goblins--port-holding snapshot "127.0.0.1" 8080))
    (should-not (goblins--port-holding snapshot "127.0.0.1" 8000))
    (should-not (goblins--port-holding snapshot "127.0.0.1" 0))
    (should (equal (goblins--port-conflict snapshot (goblins-test--port-request "r" "s3" "5173"))
                   "127.0.0.1:5173 is held by scope work (scope)"))
    (should (equal (goblins--port-free-after snapshot "127.0.0.1" 5173) 5174))
    (should (equal (goblins--port-side-spec (goblins-test--port-request "r" "s3" "5173") "0")
                   "0:5173"))))

(ert-deftest goblins-status-shows-ports-and-asks-for-a-free-host-side ()
  (goblins-test--ports (list (goblins-test--port-request "p1" "s2" "8000")
                             (goblins-test--port-request "p2" "s3" "5173"))
    (with-current-buffer source
      (goblins--render)
      (let ((text (buffer-string)))
        ;; Agent rows carry their own forwards and what they ask for.
        (should (string-match-p "moggle .*⇄ 41873→9229" text))
        (should (string-match-p "snaggle .*◆ port" text))
        (should (string-match-p "brindle .*⇄ 9000  ◆ port" text))
        ;; A request whose host side is taken says so and what is free.
        (should (string-match-p "brindle +port +5173  ✕ 127.0.0.1:5173 is held by scope work (scope) · a offers 5174" text))
        (should-not (string-match-p "snaggle +port +8000  ✕" text))
        ;; Every forward, folded under one heading that counts the exposed.
        (should (string-match-p "Port mappings (4)  ⚠ 1 exposed" text)))
      (magit-section-show (magit-get-section '((goblins-section . forwards) (goblins-section . root))))
      (should (string-match-p "⚠ 0.0.0.0:8080 +→ scope work:3000 +scope work +scope +0.0.0.0:8080:3000"
                              (buffer-string)))
      (should (string-match-p "127.0.0.1:41873 +→ scope work:9229 +moggle +host +0:9229"
                              (buffer-string)))
      ;; a on the taken one offers the free port; on the free one, it asks nothing.
      (let (sent prompts)
        (cl-letf (((symbol-function 'goblins--request)
                   (lambda (_method params _callback) (push params sent)))
                  ((symbol-function 'read-string)
                   (lambda (prompt &optional initial &rest _) (push (list prompt initial) prompts)
                     initial)))
          (goblins-test--goto "p2")
          (goblins-accept)
          (should (equal (plist-get (car sent) :port) "5174"))
          (should (equal (cadr (car prompts)) "5174"))
          (goblins-test--goto "p1")
          (goblins-accept)
          (should-not (plist-member (car sent) :port))
          (should (= (length prompts) 1))))
      ;; P on an agent opens its network.
      (goblins-test--goto-agent "s1")
      (let (opened)
        (cl-letf (((symbol-function 'goblins-ports)
                   (lambda (source target) (setq opened (list source target)))))
          (call-interactively (key-binding "P")))
        (should (equal opened (list source '(session . "s1"))))))))

(ert-deftest goblins-ports-shows-requests-forwards-and-unforwarded-listeners ()
  (goblins-test--ports (list (goblins-test--port-request "p1" "s2" "8000"))
    (with-current-buffer (goblins--ports-buffer source '(session . "s2"))
      ;; A member of a scope shows the scope's network.
      (should (equal (buffer-name) "*Goblins ports: scope work*"))
      (should (equal scans '((scope . "work"))))
      (should-not calls)
      (let ((text (buffer-string)))
        (should (string-match-p "Ports of scope work  3 forwarded · 0 to the host · 2 listening only · 1 request" text))
        (should (string-match-p "members moggle, snaggle" text))
        (should (string-match-p "◆ snaggle +wants 8000 +\"Preview the docs\"\n +● listening: python3 (snaggle, pid 88)  · no Goblins forward holds 127.0.0.1:8000" text))
        (should (string-match-p "● 127.0.0.1:5173 +→ 5173 +node (moggle, pid 41) +scope work +scope" text))
        (should (string-match-p "◌ 0.0.0.0:8080 +→ 3000 +nothing listening +scope work +scope +⚠ every interface" text))
        (should (string-match-p "● 127.0.0.1:41873 +→ 9229 .*moggle +host +0:9229" text))
        (should (string-match-p "○ 8000 +127.0.0.1 +python3 (snaggle, pid 88)" text))
        (should (string-match-p "○ 5432 +0.0.0.0 +unattributed" text))
        (should-not (string-match-p "brindle\\|9000" text)))
      (let ((goto (lambda (text) (goto-char (point-min)) (search-forward text) (beginning-of-line))))
        ;; RET opens a forward, w copies its URL.
        (let (browsed)
          (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url))))
            (funcall goto "0.0.0.0:8080")
            (goblins-ports-dwim))
          (should (equal browsed "http://127.0.0.1:8080/")))
        (let ((kill-ring nil))
          (goblins-ports-copy-url)
          (should (equal (car kill-ring) "http://127.0.0.1:8080/")))
        ;; RET on a listener forwards the same port for the goblin holding it.
        (funcall goto "○ 8000")
        (goblins-ports-dwim)
        (should (equal (car calls) '(ports.forward (:session "s2" :specs ["8000"]))))
        ;; It reads the listeners again.
        (should (= (length scans) 2))
        ;; f offers 0:PORT where the host port is taken, and asks for the member.
        (funcall goto "○ 5432")
        (cl-letf (((symbol-function 'read-string) (lambda (_p &optional initial &rest _) initial))
                  ((symbol-function 'goblins--read-goblin)
                   (lambda (_prompt _source sessions)
                     (should (equal (mapcar (lambda (s) (plist-get s :id)) sessions) '("s1" "s2")))
                     (cons source "s1"))))
          (call-interactively #'goblins-ports-forward))
        (should (equal (car calls) '(ports.forward (:session "s1" :specs ["5432"]))))
        ;; d removes a forward from its holder after confirming.
        (funcall goto "127.0.0.1:41873")
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil)))
          (goblins-ports-remove))
        (should-not (eq (caar calls) 'ports.remove))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
          (goblins-ports-remove)
          (should (equal (car calls) '(ports.remove (:session "s1" :selectors ["127.0.0.1:41873"]))))
          (funcall goto "0.0.0.0:8080")
          (goblins-ports-remove)
          (should (equal (car calls) '(ports.remove (:scope "work" :selectors ["0.0.0.0:8080"])))))
        ;; a, h and d decide the request.
        (let (decided)
          (cl-letf (((symbol-function 'goblins--decide-record)
                     (lambda (record approved &optional _shown port)
                       (push (list (plist-get record :id) approved port) decided)))
                    ((symbol-function 'read-string) (lambda (&rest _) "0")))
            (funcall goto "◆ snaggle")
            (goblins-ports-approve)
            (goblins-ports-host-side)
            (forward-line 1)
            (goblins-ports-remove))
          (should (equal (reverse decided) '(("p1" t nil) ("p1" t "0:8000") ("p1" nil nil))))))
      ;; A folded group stays folded when the snapshot redraws it.
      (let ((group (magit-get-section '((goblins-section . listeners) (goblins-section . root)))))
        (magit-section-hide group))
      (goblins--ports-render)
      (should (oref (magit-get-section '((goblins-section . listeners) (goblins-section . root))) hidden))
      ;; A failed read says so and drops the listeners it had.
      (setq goblins--ports-list nil goblins--ports-error "gone")
      (goblins--ports-render)
      (should (string-match-p "listeners not read: gone" (buffer-string)))
      (should (string-match-p "3 forwarded · 0 to the host · \\? listening only" (buffer-string)))
      (should-not (string-match-p "○\\|●\\|◌\\|python3" (buffer-string)))
      ;; The forwards and the request stay usable.
      (goto-char (point-min))
      (search-forward "0.0.0.0:8080")
      (should (goblins--ports-at-point 'forward))
      (goto-char (point-min))
      (search-forward "◆ snaggle")
      (should (goblins--ports-at-point 'request)))))

;; A reverse moggle holds: its goblin port 5432 leads to the host's 15432.
(defconst goblins-test--port-reverse
  '(:direction "reverse" :host_address "127.0.0.1" :host_port 15432 :goblin_port 5432
    :spec "15432:5432" :source "host" :ipv4_only t))

(ert-deftest goblins-ports-show-and-remove-reverses ()
  (should (equal (goblins--port-label goblins-test--port-reverse) "15432 ← 5432 (127.0.0.1 only)"))
  (should (equal (goblins--port-label goblins-test--port-reverse t) "15432←5432"))
  (goblins-test--ports nil
    (with-current-buffer source
      (let* ((sessions (append (plist-get goblins--snapshot :sessions) nil))
             (moggle (copy-sequence (car sessions))))
        (setq moggle (plist-put moggle :ports (vconcat (plist-get moggle :ports)
                                                       (list goblins-test--port-reverse))))
        (setq goblins--snapshot (plist-put goblins--snapshot :sessions
                                           (vconcat (list moggle) (cdr sessions)))))
      ;; The status buffer lists it with the forwards, toward the host.
      (goblins--render)
      (should (string-match-p "Port mappings (5)" (buffer-string)))
      (magit-section-show (magit-get-section '((goblins-section . forwards) (goblins-section . root))))
      (should (string-match-p "127.0.0.1:15432 +← scope work:5432 +moggle +host +15432:5432 (127.0.0.1 only)"
                              (buffer-string))))
    (with-current-buffer (goblins--ports-buffer source '(session . "s1"))
      (let ((text (buffer-string)))
        ;; Its own socket on 5432 is not listed as unmapped.
        (should (string-match-p "3 forwarded · 1 to the host · 1 listening only" text))
        (should (string-match-p "← 127.0.0.1:15432 +← 5432 +reverse (127.0.0.1 only) +moggle +host" text))
        (should-not (string-match-p "○ 5432" text)))
      (goto-char (point-min))
      (search-forward "← 127.0.0.1:15432")
      ;; It has no URL to open or copy.
      (should-error (goblins-ports-browse) :type 'user-error)
      (should-error (goblins-ports-copy-url) :type 'user-error)
      ;; d removes it by its goblin port, as a reverse.
      (let (prompt)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) t)))
          (goblins-ports-remove))
        (should (equal prompt "Remove reverse 127.0.0.1:15432 ← 5432? "))
        (should (equal (car calls) '(ports.remove (:session "s1" :selectors ["5432"]
                                                            :direction "reverse"))))))
    ;; RET on its sidebar row opens the goblin's ports, not a browser.
    (let ((sidebar (generate-new-buffer " *goblins test sidebar*")))
      (unwind-protect
          (with-current-buffer sidebar
            (goblins-sidebar-mode)
            (setq goblins--sidebar-source source goblins--directory "/tmp/goblins-test")
            (goblins-test--show-all)
            (goto-char (goblins--sidebar-find '(port "s1" reverse 5432)))
            (let (shown)
              (cl-letf (((symbol-function 'goblins--ports-buffer)
                         (lambda (_source target) (setq shown target) (current-buffer)))
                        ((symbol-function 'goblins--display-main) #'ignore)
                        ((symbol-function 'browse-url) (lambda (&rest _) (error "No browser"))))
                (goblins-sidebar-dwim))
              (should (equal shown '(session . "s1")))))
        (kill-buffer sidebar)))))

(ert-deftest goblins-ports-reads-listeners-only-while-shown ()
  (goblins-test--ports nil
    (let ((goblins-ports-refresh-interval 5) timers fetched)
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (delay repeat fn arg) (push (list delay repeat fn arg) timers) 'timer))
                ((symbol-function 'cancel-timer) (lambda (timer) (push (list 'cancel timer) timers))))
        (let ((buffer (goblins--ports-buffer source '(scope . "work"))))
          (setq fetched (length scans))
          (should (equal (car timers) (list 5 5 #'goblins--ports-tick buffer)))
          (goblins--ports-tick buffer)
          (should (= (length scans) fetched))
          (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t)))
            (goblins--ports-tick buffer))
          (should (= (length scans) (1+ fetched)))
          (kill-buffer buffer)
          (should (equal (car timers) '(cancel timer))))))))

(ert-deftest goblins-ports-keys-work-under-evil ()
  (skip-unless (require 'evil nil t))
  (evil-define-key* 'motion goblins-test-shadow-mode-map "f" #'ignore "d" #'ignore)
  (with-temp-buffer
    (goblins-ports-mode)
    (evil-local-mode 1)
    (goblins-test-shadow-mode 1)
    (evil-normalize-keymaps)
    (unwind-protect
        (progn
          (should (eq evil-state 'motion))
          (dolist (binding '(("RET" . goblins-ports-dwim) ("f" . goblins-ports-forward)
                             ("r" . goblins-ports-reverse)
                             ("a" . goblins-ports-approve) ("h" . goblins-ports-host-side)
                             ("d" . goblins-ports-remove) ("w" . goblins-ports-copy-url)
                             ("o" . goblins-ports-browse) ("gr" . goblins-ports-refresh)
                             ("j" . magit-section-forward) ("k" . magit-section-backward)
                             ("TAB" . magit-section-toggle) ("q" . quit-window)))
            (should (eq (key-binding (kbd (car binding))) (cdr binding))))
          (should (eq (key-binding "gg") #'evil-goto-first-line)))
      (evil-local-mode -1)))
  ;; The status buffer, the popup and the sidebar take the new keys too.
  (with-temp-buffer
    (goblins-status-mode)
    (evil-local-mode 1)
    (unwind-protect (should (eq (key-binding "P") #'goblins-status-ports))
      (evil-local-mode -1)))
  (with-temp-buffer
    (goblins-request-popup-mode)
    (evil-local-mode 1)
    (unwind-protect
        (progn (should (eq (key-binding "h") #'goblins-request-popup-host-side))
               (should (eq (key-binding "0") #'goblins-request-popup-any-port)))
      (evil-local-mode -1)))
  (with-temp-buffer
    (goblins-sidebar-mode)
    (evil-local-mode 1)
    (unwind-protect
        (progn (should (eq (key-binding "P") #'goblins-sidebar-ports))
               (should (eq (key-binding "w") #'goblins-sidebar-copy-url))
               (should (eq (key-binding "K") #'goblins-sidebar-stop)))
      (evil-local-mode -1))))

(ert-deftest goblins-request-popup-shows-and-decides-a-port-request ()
  (goblins-test--ports (list (goblins-test--port-request "p2" "s3" "5173"))
    (let ((popup (goblins--popup-buffer))
          (goblins-request-popups t)
          decided)
      (unwind-protect
          (with-current-buffer popup
            (setq goblins--view-source source goblins--view-session "s3"
                  goblins--popup-listeners nil)
            ;; Read once per request, in the background.
            (let (reads)
              (cl-letf (((symbol-function 'goblins--ports-scan-start)
                         (lambda (_source target callback) (push (cons target callback) reads) nil)))
                (goblins--popup-render)
                (should (string-match-p "Right now: +reading…" (buffer-string)))
                (goblins--popup-render)
                (should (equal (mapcar #'car reads) '((session . "s3"))))
                ;; A failed read says so; the rest still shows.
                (funcall (cdar reads) "no such goblin")
                (should (string-match-p "Right now: +not read: no such goblin" (buffer-string)))
                (should (string-match-p "Host side: +✕" (buffer-string)))))
            (setq goblins--popup-listeners (append (list source "p2") goblins-test--port-listing))
            (goblins--popup-render)
            (let ((text (buffer-string)))
              (should (string-match-p "brindle asks to forward a port" text))
              (should (string-match-p "Wants: +127.0.0.1:5173 → 5173" text))
              (should (string-match-p "Reason: +Preview the docs" text))
              (should (string-match-p "Right now: +● 5173 is listening: node (moggle, pid 41)" text))
              (should (string-match-p "Host side: +✕ 127.0.0.1:5173 is held by scope work (scope); 5174 had no Goblins forward" text))
              ;; Taken: a is not offered.
              (should (string-match-p "^h other host side   0 any free host port   d deny" text)))
            (cl-letf (((symbol-function 'goblins--decide-record)
                       (lambda (record approved &optional _shown port)
                         (push (list (plist-get record :id) approved port) decided)))
                      ((symbol-function 'read-string) (lambda (_p &optional initial &rest _) initial)))
              (goblins-request-popup-any-port)
              (goblins-request-popup-host-side)
              ;; a asks too, as its host side is taken, offering the free port.
              (goblins-request-popup-accept))
            (should (equal (reverse decided)
                           '(("p2" t "0:5173") ("p2" t "5174") ("p2" t "5174")))))
        (kill-buffer popup)))))

(ert-deftest goblins-sidebar-lists-forwards-in-unfolded-goblins-only ()
  (goblins-test--sidebar (append goblins-test--port-sessions nil)
    (with-current-buffer source
      (setq goblins--snapshot (plist-put goblins--snapshot :scopes goblins-test--port-scopes)
            goblins--snapshot (plist-put goblins--snapshot :permissions [])))
    (let ((goblins-sidebar-port-icon '(:text "↦")))
      (goblins-test--show-all)
      (let ((plain (goblins-test--sidebar-plain)))
        ;; Own forwards first, then the scope's, the tag at the right edge.
        (should (string-match-p
                 (regexp-quote (concat "  › moggle\n    claude\n"
                                       (goblins-test--row "    ↦ 41873 → 9229" "host")
                                       (goblins-test--row "    ↦ 5173" "scope")
                                       (goblins-test--row "    ↦ 0.0.0.0:8080 → 3000 ⚠" "scope")))
                 plain))
        (should (string-match-p (regexp-quote (goblins-test--row "    ↦ 9000" "req")) plain)))
      ;; Folded: nothing new.
      (setq goblins--sidebar-view 'overview)
      (goblins--sidebar-render)
      (should-not (string-match-p "↦" (goblins-test--sidebar-plain)))
      ;; Past the limit, the last line counts the rest and opens the network.
      (let ((goblins-sidebar-port-lines 2))
        (goblins-test--show-all)
        (should (string-match-p "    ↦ 41873 → 9229 +host\n    ↦ \\+ 2 more ports\n"
                                (goblins-test--sidebar-plain)))
        (goto-char (goblins--sidebar-find '(port "s1" more)))
        (let (shown)
          (cl-letf (((symbol-function 'goblins--ports-buffer)
                     (lambda (_source target) (setq shown target) (current-buffer)))
                    ((symbol-function 'goblins--display-main) #'ignore))
            (goblins-sidebar-dwim))
          (should (equal shown '(session . "s1"))))
        ;; K there removes nothing and never stops the goblin.
        (cl-letf (((symbol-function 'goblins--host-call)
                   (lambda (&rest _) (error "No call may be made")))
                  ((symbol-function 'y-or-n-p) (lambda (&rest _) (error "Nothing to confirm"))))
          (should-error (goblins-sidebar-stop) :type 'user-error)))
      (goblins-test--show-all)
      ;; Point stops on a forward and is restored there.
      (goto-char (goblins--sidebar-find '(id . "s1")))
      (goblins-sidebar-next)
      (should (equal (goblins--sidebar-key-at (point)) '(port "s1" "127.0.0.1" 41873)))
      (goblins-sidebar-next)
      (should (equal (goblins--sidebar-key-at (point)) '(port "s1" "127.0.0.1" 5173)))
      (goblins--sidebar-render)
      (should (equal (goblins--sidebar-key-at (point)) '(port "s1" "127.0.0.1" 5173)))
      (should (equal (goblins--sidebar-goblin-at-point) (cons source "s1")))
      ;; RET opens it, w copies its URL, K removes the scope's forward.
      (let (browsed (kill-ring nil) calls)
        (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url)))
                  ((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt calls) t))
                  ((symbol-function 'goblins--host-call)
                   (lambda (_source method params) (push (list method params) calls))))
          (goblins-sidebar-dwim)
          (goblins-sidebar-copy-url)
          (goblins-sidebar-stop))
        (should (equal browsed "http://127.0.0.1:5173/"))
        (should (equal (car kill-ring) "http://127.0.0.1:5173/"))
        (should (equal (reverse calls)
                       '("Remove forward 127.0.0.1:5173 → 5173 until scope work starts again? "
                         (ports.remove (:scope "work" :selectors ["127.0.0.1:5173"])))))))))

(ert-deftest goblins-ports-read-listeners-on-a-connection-of-their-own ()
  ;; The read is the CLI's, never a call on the status buffer's connection.
  (let* ((script (make-temp-file "goblins-test-cli"))
         (args-file (make-temp-file "goblins-test-args"))
         (source (generate-new-buffer " *goblins test source*"))
         (goblins-executable script)
         results)
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "#!/bin/sh\nprintf '%s\\n' \"$@\" > " args-file "\n"
                    "case \"$*\" in *fail*) echo 'goblins: no such goblin' >&2; exit 1;; esac\n"
                    "echo '{\"mappings\": [], \"listeners\": [{\"address\": \"127.0.0.1\", \"port\": 3000, \"pid\": 4, \"program\": \"node\", \"agent_name\": \"a\"}], \"omitted\": 0}'\n"))
          (set-file-modes script #o700)
          (with-current-buffer source (setq goblins--directory "/tmp/goblins-test"))
          (cl-letf (((symbol-function 'goblins--host-call)
                     (lambda (&rest _) (error "Used the shared connection"))))
            (dolist (target '((scope . "work") (session . "fail")))
              (let ((done nil))
                (goblins--ports-scan-start source target (lambda (r) (push r results) (setq done t)))
                (goblins-test--wait (lambda () done)))))
          (should (equal (cadr results)
                         '(:mappings nil :listeners ((:address "127.0.0.1" :port 3000 :pid 4
                                                      :program "node" :agent_name "a"))
                           :omitted 0)))
          (should (equal (car results) "goblins: no such goblin"))
          (should (string-match-p "--state-dir\n/tmp/goblins-test\nport\nlist\n--json\nfail\n"
                                  (with-temp-buffer (insert-file-contents args-file) (buffer-string)))))
      (delete-file script) (delete-file args-file) (kill-buffer source))))

(ert-deftest goblins-ports-drop-overtaken-reads-and-keep-daemons-apart ()
  (goblins-test--ports nil
    (let (pending)
      (cl-letf (((symbol-function 'goblins--ports-scan-start)
                 (lambda (_source target callback) (push (cons target callback) pending) nil)))
        (with-current-buffer (goblins--ports-buffer source '(scope . "work"))
          (should (string-match-p "reading listeners…" (buffer-string)))
          (let ((old (cdr (car pending))))
            ;; A newer read starts; the older answer arrives last and is dropped.
            (goblins-ports-refresh)
            (funcall (cdr (car pending)) goblins-test--port-listing)
            (should (string-match-p "○ 8000" (buffer-string)))
            (funcall old "stale failure")
            (should-not goblins--ports-error)
            (should (string-match-p "○ 8000" (buffer-string)))))
        ;; Another daemon's scope of the same name has its own buffer.
        (let ((other (generate-new-buffer " *goblins test other*")))
          (unwind-protect
              (progn
                (with-current-buffer other
                  (goblins-status-mode)
                  (setq goblins--directory "/tmp/goblins-other"
                        goblins--snapshot (goblins-test--port-snapshot)))
                (let ((mine (goblins--ports-buffer source '(scope . "work")))
                      (theirs (goblins--ports-buffer other '(scope . "work"))))
                  (should-not (eq mine theirs))
                  (should (eq (buffer-local-value 'goblins--ports-source mine) source))
                  (should (eq (buffer-local-value 'goblins--ports-source theirs) other))
                  (should (eq (goblins--ports-buffer source '(scope . "work")) mine))))
            (kill-buffer other)))))))

(ert-deftest goblins-ports-match-listeners-as-the-forward-reaches-them ()
  (let ((listing (list :listeners '((:address "192.168.1.5" :port 5173 :pid 1 :program "lan" :agent_name "a")
                                    (:address "::1" :port 5173 :pid 2 :program "v6" :agent_name "a")
                                    (:address "0.0.0.0" :port 3000 :pid 3 :program "any" :agent_name "a"))
                       :omitted 0)))
    ;; Not a single other interface; IPv6 loopback when IPv4 has none.
    (should (equal (plist-get (cdr (goblins--ports-listening listing 5173)) :program) "v6"))
    (should (equal (plist-get (cdr (goblins--ports-listening listing 3000)) :program) "any"))
    (should (equal (goblins--ports-listening listing 8000) '(idle)))
    ;; A truncated listing does not claim nothing listens.
    (should (equal (goblins--ports-listening (plist-put (copy-sequence listing) :omitted 3) 8000)
                   '(unknown))))
  (goblins-test--ports nil
    (let ((goblins-test--port-listing
           (list :listeners '((:address "192.168.1.5" :port 5173 :pid 1 :program "lan" :agent_name "moggle"))
                 :omitted 2)))
      (with-current-buffer (goblins--ports-buffer source '(scope . "work"))
        (let ((text (buffer-string)))
          ;; The interface-only socket is not behind the forward on 5173.
          (should (string-match-p "· 127.0.0.1:5173 +→ 5173 +not among those shown" text))
          (should (string-match-p "○ 5173 +192.168.1.5 +lan" text))
          (should (string-match-p "2 listeners omitted" text)))
        ;; RET will not forward a socket the forward would not reach.
        (goto-char (point-min))
        (search-forward "○ 5173")
        (let ((err (should-error (goblins-ports-dwim) :type 'user-error)))
          (should (string-match-p "would not reach 192.168.1.5:5173" (cadr err))))
        (should-not calls)))))

(ert-deftest goblins-ports-reverse-sends-the-spec-for-a-member ()
  (goblins-test--ports nil
    (with-current-buffer (goblins--ports-buffer source '(scope . "work"))
      (let (shown)
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "15432:5432"))
                  ((symbol-function 'goblins--read-goblin) (lambda (&rest _) (cons source "s1")))
                  ((symbol-function 'message) (lambda (&rest args) (setq shown (apply #'format args)))))
          (call-interactively (key-binding "r")))
        (should (equal (car calls) '(ports.reverse (:session "s1" :specs ["15432:5432"]))))
        (should (equal shown "localhost:5432 -> host 127.0.0.1:15432 (127.0.0.1 only)"))))))

(ert-deftest goblins-port-conflicts-and-exposure-follow-the-server ()
  (let ((snapshot (list :sessions [] :scopes
                        [(:name "w" :ports [(:host_address "::" :host_port 7000 :goblin_port 1 :spec "x" :source "host")
                                            (:host_address "10.0.0.2" :host_port 7001 :goblin_port 1 :spec "x" :source "host")])])))
    ;; Another address family never collides; a wildcard of the same one does.
    (should-not (goblins--port-holding snapshot "127.0.0.1" 7000))
    (should (goblins--port-holding snapshot "::1" 7000))
    (should-not (goblins--port-holding snapshot "127.0.0.1" 7001))
    (should (goblins--port-holding snapshot "0.0.0.0" 7001)))
  (should-not (goblins--port-exposure "127.0.0.2"))
  (should-not (goblins--port-exposure "::1"))
  (should (equal (goblins--port-exposure "0.0.0.0") "every interface"))
  (should (equal (goblins--port-exposure "10.0.0.2") "10.0.0.2 only"))
  (should (equal (goblins--port-label '(:host_address "127.0.0.2" :host_port 80 :goblin_port 80))
                 "127.0.0.2:80")))

(ert-deftest goblins-forwards-of-a-remote-daemon-are-not-opened-here ()
  (let ((source (generate-new-buffer " *goblins test source*"))
        (mapping '(:host_address "127.0.0.1" :host_port 5173 :goblin_port 5173))
        browsed (kill-ring nil))
    (unwind-protect
        (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq browsed url)))
                  ((symbol-function 'goblins--daemon-destination)
                   (lambda (directory) (and (equal directory "/ssh:buildbox:/s") "buildbox"))))
          (with-current-buffer source (setq goblins--directory "/ssh:buildbox:/s"))
          (let ((err (should-error (goblins--browse-forward source mapping) :type 'user-error)))
            (should (string-match-p "on buildbox, not this machine; reach it with ssh -L 5173:127.0.0.1:5173 buildbox"
                                    (cadr err))))
          (should-not browsed)
          (should (equal (goblins--copy-forward-url source mapping) "Copied http://127.0.0.1:5173/ (on buildbox)"))
          ;; The tunnel reaches the address the forward is bound to.
          (let ((err (should-error (goblins--browse-forward
                                    source '(:host_address "::" :host_port 8080 :goblin_port 1))
                                   :type 'user-error)))
            (should (string-match-p "http://\\[::1\\]:8080/ is on buildbox.*ssh -L 8080:\\[::1\\]:8080 buildbox"
                                    (cadr err))))
          (with-current-buffer source (setq goblins--directory "/tmp/goblins-test"))
          (goblins--browse-forward source mapping)
          (should (equal browsed "http://127.0.0.1:5173/"))
          ;; With its status buffer gone, the machine is unknown: nothing opens.
          (setq browsed nil)
          (kill-buffer source)
          (should-error (goblins--browse-forward source mapping) :type 'user-error)
          (kill-new "kept")
          (should-error (goblins--copy-forward-url source mapping) :type 'user-error)
          (should (equal (car kill-ring) "kept"))
          (should-not browsed))
      (when (buffer-live-p source) (kill-buffer source)))))

(ert-deftest goblins-ports-forward-only-for-a-running-goblin-of-the-network ()
  ;; Scope work's last member is stopping or has stopped, while a goblin of
  ;; another network still runs.
  (dolist (state '("stopping" "stopped"))
    (goblins-test--ports nil
      (with-current-buffer (goblins--ports-buffer source '(scope . "work"))
        (with-current-buffer source
          (setq goblins--snapshot
                (plist-put goblins--snapshot :sessions
                           (vconcat (mapcar (lambda (s)
                                              (pcase (plist-get s :id)
                                                ("s1" (plist-put (copy-sequence s) :state state))
                                                ("s2" (plist-put (copy-sequence s) :state "stopped"))
                                                (_ s)))
                                            goblins-test--port-sessions)))))
        (goblins--ports-render)
        (goto-char (point-min))
        (search-forward "○ 5432")
        (cl-letf (((symbol-function 'goblins--read-goblin)
                   (lambda (&rest _) (error "Offered a goblin")))
                  ((symbol-function 'read-string) (lambda (_p &optional initial &rest _) initial)))
          (let ((err (should-error (goblins-ports-dwim) :type 'user-error)))
            (should (equal (cadr err) "No goblin runs in this network to hold a forward")))
          (should-error (call-interactively #'goblins-ports-forward) :type 'user-error))
        (should-not calls)))))

;;; Launch presets.

(require 'goblins-presets)

(defmacro goblins-test--presets (&rest body)
  "Run BODY against a fake status buffer and daemon.
`calls' records (METHOD . PARAMS) of each request, newest first; `reply' is
a function of METHOD and PARAMS answering it (default: accept);
`project-values' is an alist of dir-locals, read `project-reads' times;
`answers' feed text prompts,
`raid-names' the Raid name prompt (`raid-history' records its M-n value) and
`joins' the y-or-n-p answers; `opened' records the sessions whose
terminals open, `hidden' those attached hidden, and `said' the last message.
A terminal is a buffer from (terminal-of SESSION); one not hidden is shown
with its display function and becomes the selected goblin, as
`goblins--open-terminal' does.  `status' is the status buffer."
  (declare (indent 0))
  `(let* ((status (generate-new-buffer " *goblins-test-preset*"))
          (count 0) (project-reads 0)
          calls reply project-values answers joins opened hidden said terminals
          raid-names raid-history
          (goblins--last-goblin goblins--last-goblin)
          (goblins--previous-goblin goblins--previous-goblin)
          (terminal-live t) (accepted (make-hash-table :test #'equal))
          ;; The daemon keeps accepted starts by key and replays them.
          (accept (lambda (method params)
                    (pcase method
                      ('sessions.start
                       (or (gethash (plist-get params :key) accepted)
                           (puthash (plist-get params :key)
                                    (progn
                                      (setq count (1+ count))
                                      (list :session (format "s%d" count)
                                            :agent_name (or (plist-get params :agent_name)
                                                            (format "auto%d" count))
                                            :state "starting"))
                                    accepted)))
                      (_ (list :accepted t))))))
     (with-current-buffer status
       (setq-local goblins--directory "/tmp/goblins-test")
       (setq-local goblins--connection 'connection)
       (setq-local goblins--instance "instance-1")
       (setq-local goblins--subscription "subscription")
       (setq-local goblins--snapshot '(:sessions [] :raids [])))
     (unwind-protect
         (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                   ((symbol-function 'goblins--resolve-directory) (lambda () "/tmp/goblins-test"))
                   ((symbol-function 'goblins--check-launch-directory) #'ignore)
                   ((symbol-function 'goblins--connect) (lambda (_) status))
                   ((symbol-function 'goblins--configurations)
                    (lambda (_) goblins-test--launch-configs))
                   ((symbol-function 'goblins--launch-directory) (lambda () "/src/app/"))
                   ((symbol-function 'goblins--project-values)
                    (lambda (directory variables)
                      (should (equal directory "/src/app/"))
                      (setq project-reads (1+ project-reads))
                      (mapcar (lambda (variable)
                                (cons variable (alist-get variable project-values)))
                              variables)))
                   ((symbol-function 'jsonrpc-request)
                    (lambda (_connection method params &rest _)
                      (push (cons method params) calls)
                      (funcall (or reply accept) method params)))
                   ((symbol-function 'goblins--open-terminal)
                    (lambda (session _agent-name _cwd &optional display hide)
                      (push session opened)
                      (let ((buffer (generate-new-buffer
                                     (format " *goblins-test-terminal %s*" session))))
                        (push (cons session buffer) terminals)
                        (if hide
                            (push session hidden)
                          (funcall (or display #'goblins--display-new-agent) buffer)
                          (goblins--note-selected (cons "/tmp/goblins-test" session)))
                        buffer)))
                   ((symbol-function 'goblins--terminal-live-p) (lambda (_) terminal-live))
                   ((symbol-function 'completing-read)
                    (lambda (&rest _) (pop answers)))
                   ((symbol-function 'read-string) (lambda (&rest _) (pop answers)))
                   ((symbol-function 'read-from-minibuffer)
                    (lambda (prompt _initial _keymap _read _hist default)
                      (should (equal prompt "Raid name: "))
                      (push default raid-history)
                      (or (pop raid-names) (signal 'quit nil))))
                   ((symbol-function 'y-or-n-p) (lambda (&rest _) (pop joins)))
                   ((symbol-function 'sit-for) #'ignore)
                   ((symbol-function 'message)
                    (lambda (format &rest arguments)
                      (setq said (and format (apply #'format-message format arguments))))))
           (cl-flet ((terminal-of (session) (alist-get session terminals nil nil #'equal)))
             (ignore #'terminal-of)
             (save-window-excursion
               (let ((goblins-launch-presets
                      '((solo :configuration "claude" :options (("model" . "opus"))
                              :prompt "Hello.")
                        (dev-team
                         :raid "dev-team"
                         :members ((:role "planner" :configuration "claude")
                                   (:role "reviewer" :configuration "shell" :name "reviewer"
                                    :detached t :prompt "Wait for review requests."))))))
                 ,@body))))
       (mapc (lambda (entry) (kill-buffer (cdr entry))) terminals)
       (kill-buffer status))))

(defun goblins-test--preset-show (status sessions &optional raids)
  "Publish SESSIONS and RAIDS in STATUS's snapshot, as a subscription update."
  (with-current-buffer status
    (setq goblins--snapshot (list :sessions (vconcat sessions) :raids (vconcat raids)))
    (goblins--run-launch-waiters)))

(defun goblins-test--methods (calls)
  "The methods of CALLS, oldest first."
  (mapcar #'car (reverse calls)))

(ert-deftest goblins-presets-are-checked-before-launching ()
  (should (equal (goblins--preset-plan 'solo '(:configuration "claude"))
                 '(nil ((:configuration "claude")) nil nil)))
  ;; :focus changes nothing in a single goblin.
  (should (equal (goblins--preset-plan 'solo '(:configuration "claude" :focus t))
                 '(nil ((:configuration "claude" :focus t)) nil nil)))
  ;; A raid shows one by default; its focus member is the one with :focus t,
  ;; else the first attached one, and none when every member is detached.
  (should (equal (cddr (goblins--preset-plan
                        'team '(:members ((:configuration "a" :detached t)
                                          (:configuration "b" :focus nil)
                                          (:configuration "c")))))
                 '(one 1)))
  (should (equal (cddr (goblins--preset-plan
                        'team '(:show workspace :members ((:configuration "a")
                                                          (:configuration "b" :focus t)))))
                 '(workspace 1)))
  (should (equal (cddr (goblins--preset-plan
                        'team '(:show none :members ((:configuration "a" :focus t)))))
                 '(none 0)))
  (should (equal (cddr (goblins--preset-plan
                        'team '(:show all :members ((:configuration "a" :detached t)))))
                 '(all nil)))
  ;; Without :raid, or with :raid nil, the name is asked for, whatever the
  ;; preset's name.
  (dolist (preset '((dev-team :members ((:configuration "a")))
                    (Team :raid nil :members ((:configuration "a")))))
    (should (eq (car (goblins--preset-plan (car preset) (cdr preset))) 'ask)))
  (should (equal (car (goblins--preset-plan 'Team '(:raid "crew" :members ((:configuration "a")))))
                 "crew"))
  (should (equal (car (goblins--preset-plan 'team '(:raid "ask" :members ((:configuration "a")))))
                 "ask"))
  (dolist (bad '((solo :configuration "claude" :role "planner")
                 (solo :options nil)
                 (team :configuration "claude" :members ((:configuration "a")))
                 (team :members ((:role "planner")))
                 (team :members nil)
                 (team :raid "Crew" :members ((:configuration "a")))
                 (team :raid crew :members ((:configuration "a")))
                 (team :raid ask :members ((:configuration "a")))
                 (team :members ((:configuration "a" :name "Bad")))
                 (solo :configuration "claude" :show one)
                 (team :show many :members ((:configuration "a")))
                 (team :show nil :members ((:configuration "a")))
                 (team :show "one" :members ((:configuration "a")))
                 (team :members ((:configuration "a" :focus t) (:configuration "b" :focus t)))
                 (team :members ((:configuration "a") (:configuration "b" :focus t
                                                                      :detached t)))
                 (team :members ((:configuration "a" :focus "yes")))))
    (should-error (goblins--preset-plan (car bad) (cdr bad)) :type 'user-error)))

(ert-deftest goblins-launch-chooses-presets-project-first ()
  (let ((candidates (goblins--preset-candidates
                     '((dev-team :configuration "codex") (local :configuration "shell"))
                     '((solo :configuration "claude") (dev-team :configuration "claude")))))
    ;; The project's preset hides the user's of the same name.
    (should (equal candidates
                   '((dev-team project (:configuration "codex"))
                     (local project (:configuration "shell"))
                     (solo user (:configuration "claude")))))
    (cl-letf (((symbol-function 'sit-for) #'ignore)
              ((symbol-function 'message) #'ignore))
      ;; Empty input picks the project preset, without one it asks again.
      (let ((answers '("")))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (pop answers))))
          (should (eq (goblins--read-preset candidates 'local) 'local))))
      (let ((answers '("" "" "solo")) metadata)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (setq metadata (funcall table "" nil 'metadata))
                     (pop answers))))
          (should (eq (goblins--read-preset candidates nil) 'solo))
          (should-not answers)
          (should (equal (funcall (alist-get 'annotation-function (cdr metadata)) "dev-team")
                         "  project"))
          ;; Shown in this order, not sorted.
          (should (eq (alist-get 'display-sort-function (cdr metadata)) #'identity))
          (let ((completions-sort 'alphabetical)
                (sort (alist-get 'display-sort-function (cdr metadata))))
            (should (equal (funcall sort (list "dev-team" "local" "solo"))
                           '("dev-team" "local" "solo")))))))))

(ert-deftest goblins-launch-starts-the-project-preset-or-asks ()
  (goblins-test--presets
    (with-temp-buffer
      ;; The project's preset, without asking.
      (setq project-values '((goblins-project-launch-preset . solo)))
      (goblins-launch)
      (should (equal (goblins-test--methods calls) '(sessions.start)))
      (should (equal (plist-get (cdar calls) :name) "claude"))
      (should (equal (gethash "model" (plist-get (cdar calls) :options)) "opus"))
      ;; With a prefix argument it asks, offering the project's presets.
      (setq calls nil answers '("dev-team")
            project-values '((goblins-project-launch-preset . solo)
                             (goblins-project-launch-presets
                              . ((dev-team :configuration "shell")))))
      (goblins-launch '(4))
      (should (equal (plist-get (cdar calls) :name) "shell"))
      (should-not (plist-get (cdar calls) :raid))
      ;; A project preset that names no defined preset is an error.
      (setq calls nil project-values '((goblins-project-launch-preset . absent)))
      (should (equal (cadr (should-error (goblins-launch) :type 'user-error))
                     "Launch preset absent is not defined"))
      (let ((goblins-launch-presets nil))
        (should (equal (cadr (should-error (goblins-launch '(4)) :type 'user-error))
                       "Launch preset absent is not defined")))
      (should-not calls)
      ;; The project scope wins over the member's and is checked first.
      (setq project-values '((goblins-project-launch-preset . solo)
                             (goblins-project-scope . "other")))
      (goblins-launch)
      (should (equal (plist-get (cdar calls) :scope) "other"))
      (setq calls nil project-values '((goblins-project-launch-preset . dev-team)
                                       (goblins-project-scope . "work")))
      (should-error (goblins-launch) :type 'user-error)
      (should-not calls))
    ;; The status buffer reads no project values: it asks.
    (with-temp-buffer
      (goblins-status-mode)
      (setq calls nil answers '("solo")
            project-values '((goblins-project-launch-preset . dev-team)))
      (goblins-launch)
      (should-not answers)
      (should (equal (plist-get (cdar calls) :name) "claude")))))

(ert-deftest goblins-launch-starts-raid-members-one-at-a-time ()
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)))
      (goblins-launch)
      ;; Only the first member until it runs.
      (should (equal (goblins-test--methods calls) '(sessions.start)))
      (should (equal (plist-get (cdar calls) :raid) "dev-team"))
      (goblins-test--preset-show status '((:id "s1" :state "starting")))
      (should (equal (length calls) 1))
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r1" :name "dev-team" :owner "s1"))))
      (should (equal (goblins-test--methods calls)
                     '(sessions.start raids.set_role sessions.start)))
      (should (equal (cdr (nth 1 calls)) '(:raid "dev-team" :session "s1" :role "planner")))
      (let ((second (cdar calls)))
        (should (equal (plist-get second :agent_name) "reviewer"))
        (should (eq (plist-get second :detached) t)))
      ;; The detached member opens no terminal but is still awaited.
      (should (equal opened '("s1")))
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r1" :name "dev-team" :owner "s1"))
                (:id "s2" :agent_name "reviewer" :state "running"
                     :raid (:id "r1" :name "dev-team" :owner "s1"))))
      (should (equal (goblins-test--methods calls)
                     '(sessions.start raids.set_role sessions.start raids.set_role
                                      messages.send)))
      (should (equal (plist-get (cdar calls) :to) "s2"))
      (should (equal (plist-get (cdar calls) :body) "Wait for review requests."))
      (should (string-match-p "launched auto1, reviewer" said)))))

(ert-deftest goblins-launch-joins-an-existing-raid-keeping-its-owner ()
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)) joins '(t))
      (goblins-test--preset-show status nil '((:id "r0" :name "dev-team" :owner "s0")))
      (goblins-launch)
      (should-not joins)
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r0" :name "dev-team" :owner "s0")))
       '((:id "r0" :name "dev-team" :owner "s0")))
      ;; Joined, not owner, and the sequence goes on.
      (should (equal (goblins-test--methods calls)
                     '(sessions.start raids.set_role sessions.start)))
      ;; Naming a new raid instead.
      (setq calls nil joins '(nil) answers '("dev-team-2"))
      (goblins-launch)
      (should (equal (plist-get (cdar calls) :raid) "dev-team-2")))))

(ert-deftest goblins-launch-stops-a-member-that-landed-in-another-raid ()
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)))
      ;; A fresh raid's first member that joined one created meanwhile is
      ;; stopped before its role, and Emacs asks again.
      (goblins-launch)
      (setq joins '(nil) answers '("crew"))
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "rx" :name "dev-team" :owner "s9")))
       '((:id "rx" :name "dev-team" :owner "s9")))
      (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop sessions.start)))
      (should (equal (cdr (nth 1 calls)) '(:session "s1")))
      (should (equal (plist-get (cdar calls) :raid) "crew"))
      (should-not joins)
      ;; A later member whose raid was replaced: stopped, and the sequence
      ;; ends with the first one still running.
      (goblins-test--preset-show
       status '((:id "s2" :agent_name "auto2" :state "running"
                     :raid (:id "r1" :name "crew" :owner "s2"))))
      (goblins-test--preset-show
       status '((:id "s2" :agent_name "auto2" :state "running"
                     :raid (:id "r1" :name "crew" :owner "s2"))
                (:id "s3" :agent_name "reviewer" :state "running"
                     :raid (:id "r2" :name "crew" :owner "s7"))))
      (should (equal (last (goblins-test--methods calls) 3)
                     '(raids.set_role sessions.start sessions.stop)))
      (should (equal (cdar calls) '(:session "s3")))
      (should (string-match-p "raid changed.*auto2 keep running" said))))
  (goblins-test--presets
    (with-temp-buffer
      ;; Joining an existing raid: the first member must show its ID.
      (setq project-values '((goblins-project-launch-preset . dev-team)) joins '(t))
      (goblins-test--preset-show status nil '((:id "r0" :name "dev-team" :owner "s0")))
      (goblins-launch)
      (setq joins '(t))
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r5" :name "dev-team" :owner "s0")))
       '((:id "r5" :name "dev-team" :owner "s0")))
      (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop sessions.start)))
      (should-not joins))))

(ert-deftest goblins-launch-stops-at-a-failing-member ()
  (dolist (detached '(nil t))
    (goblins-test--presets
      (with-temp-buffer
        (setq goblins-launch-presets
              `((team :raid "team" :members ((:configuration "claude" :detached ,detached)
                                (:configuration "shell")))))
        (setq answers '("team"))
        (goblins-launch)
        (goblins-test--preset-show
         status '((:id "s1" :agent_name "auto1" :state "failed" :detail "no Nix daemon")))
        (should (equal (goblins-test--methods calls) '(sessions.start)))
        (should (string-match-p "member 1 (claude) failed at startup: it failed: no Nix daemon"
                                said)))))
  (dolist (failing '(terminal raids.set_role messages.send))
    (goblins-test--presets
      (with-temp-buffer
        (setq goblins-launch-presets
              '((team :raid "team" :members ((:configuration "claude" :role "planner" :prompt "Go.")
                                (:configuration "shell")))))
        (setq answers '("team"))
        (setq reply (lambda (method params)
                      (if (eq method failing)
                          (signal 'jsonrpc-error
                                  '("refused" (jsonrpc-error-code . -32009)
                                    (jsonrpc-error-message . "refused")))
                        (funcall accept method params))))
        (if (eq failing 'terminal)
            (cl-letf (((symbol-function 'goblins--open-terminal)
                       (lambda (&rest _) (error "No Ghostel"))))
              (goblins-launch)
              (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop)))
              (should (string-match-p "failed at start: its terminal failed" said)))
          (goblins-launch)
          (goblins-test--preset-show
           status '((:id "s1" :agent_name "auto1" :state "running"
                         :raid (:id "r1" :name "team" :owner "s1"))))
          ;; The second member is never started.
          (should (equal (car (last (goblins-test--methods calls))) failing))
          (should (= 1 (cl-count 'sessions.start (goblins-test--methods calls))))
          (should (string-match-p (format "failed at %s: refused"
                                          (if (eq failing 'raids.set_role) "role" "prompt"))
                                  said)))))))

(ert-deftest goblins-launch-retries-only-what-the-same-daemon-can-replay ()
  ;; A start whose acceptance was lost with the connection: once the same
  ;; daemon is back, identified and subscribed, the start is repeated with
  ;; the same key and parameters and replays the session it accepted.
  (dolist (launch (list #'goblins-launch
                        (lambda () (goblins--launch "/tmp/goblins-test" "claude" "/m.json"
                                                    "/src" nil nil))))
    (goblins-test--presets
      (with-temp-buffer
        (setq answers '("solo"))
        (let ((lost t) (phases 0))
          (setq reply (lambda (method params)
                        (let ((result (funcall accept method params)))
                          (when (and lost (eq method 'sessions.start))
                            (setq lost nil)
                            (with-current-buffer status
                              (setq goblins--connection nil goblins--instance nil
                                    goblins--subscription nil))
                            (signal 'jsonrpc-error '("Server died" (jsonrpc-error-code . -1)
                                                     (jsonrpc-error-message . "Server died"))))
                          result)))
          (cl-letf (((symbol-function 'accept-process-output)
                     (lambda (&rest _)
                       (with-current-buffer status
                         (pcase (cl-incf phases)
                           (1 (setq goblins--connection 'connection-2))
                           (2 (setq goblins--instance "instance-1"))
                           (3 (setq goblins--subscription "subscription-2")))))))
            (funcall launch))
          (should (= phases 3))
          (should (equal (goblins-test--methods calls) '(sessions.start sessions.start)))
          (should (equal (cdar calls) (cdadr calls)))
          (should (= count 1))
          (should (equal opened '("s1")))))))
  ;; Once the daemon instance changed, the outcome is unknown.
  (dolist (launch (list #'goblins-launch
                        (lambda () (goblins--launch "/tmp/goblins-test" "claude" "/m.json"
                                                    "/src" nil nil))))
    (goblins-test--presets
      (with-temp-buffer
        (setq answers '("solo"))
        (setq reply (lambda (_method _params)
                      (with-current-buffer status (setq goblins--instance "instance-2"))
                      (signal 'jsonrpc-error '("Timed out"
                                               (jsonrpc-error-message . "Timed out")))))
        (condition-case err
            (funcall launch)
          (user-error (setq said (cadr err))))
        (should (equal (goblins-test--methods calls) '(sessions.start)))
        (should (string-match-p "outcome of its start is unknown" said))
        (should-not opened))))
  ;; A name taken by the time the start arrives: once more, without a name.
  (dolist (launch (list (lambda ()
                          (setq goblins-launch-presets
                                '((named :configuration "claude" :name "snikk")))
                          (goblins-launch))
                        (lambda () (goblins--launch "/tmp/goblins-test" "claude" "/m.json"
                                                    "/src" nil nil '(:agent-name "snikk")))))
    (goblins-test--presets
      (with-temp-buffer
        (setq answers '("named"))
        (setq reply (lambda (method params)
                      (if (and (eq method 'sessions.start) (plist-get params :agent_name))
                          (signal 'jsonrpc-error
                                  '("taken" (jsonrpc-error-code . -32009)
                                    (jsonrpc-error-message
                                     . "agent name 'snikk' is already in use")))
                        (funcall accept method params))))
        (funcall launch)
        (should (equal (goblins-test--methods calls) '(sessions.start sessions.start)))
        (should-not (plist-member (cdar calls) :agent_name))
        (should-not (equal (plist-get (cdar calls) :key) (plist-get (cdadr calls) :key)))
        (should (string-match-p "name snikk is taken" said))
        (should (equal opened '("s1"))))))
  ;; Any other refusal stops it.
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets '((named :configuration "claude" :name "snikk"))
            answers '("named")
            reply (lambda (_method _params)
                    (signal 'jsonrpc-error '("no" (jsonrpc-error-code . -32602)
                                             (jsonrpc-error-message . "unknown goblin")))))
      (goblins-launch)
      (should (equal (goblins-test--methods calls) '(sessions.start)))
      (should (string-match-p "failed at start: unknown goblin" said)))))

(ert-deftest goblins-launch-stops-a-wrong-raid-member-while-it-starts ()
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)) joins '(nil)
            answers '("crew"))
      (goblins-launch)
      ;; Still starting, already shown in another raid: stopped at once.
      (goblins-test--preset-show
       status '((:id "s1" :state "starting" :raid (:id "rx" :name "dev-team" :owner "s9")))
       '((:id "rx" :name "dev-team" :owner "s9")))
      (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop sessions.start)))
      (should (string-match-p "its stop was requested" (or said "")))))
  ;; A refused stop is reported, and Emacs does not try the first member again.
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)))
      (goblins-launch)
      (setq reply (lambda (method params)
                    (if (eq method 'sessions.stop)
                        (signal 'jsonrpc-error '("gone" (jsonrpc-error-code . -32004)
                                                 (jsonrpc-error-message . "no such goblin")))
                      (funcall accept method params))))
      (goblins-test--preset-show
       status '((:id "s1" :state "starting" :raid (:id "rx" :name "dev-team" :owner "s9"))))
      (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop)))
      (should (string-match-p "stopping it failed: no such goblin" said)))))

(ert-deftest goblins-launch-notices-a-terminal-that-ended-and-needs-ghostel-only-for-one ()
  (goblins-test--presets
    (with-temp-buffer
      (setq project-values '((goblins-project-launch-preset . dev-team)) terminal-live nil)
      (goblins-launch)
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r1" :name "dev-team" :owner "s1"))))
      ;; The attach client exited after the terminal opened: no role.
      (should (equal (goblins-test--methods calls) '(sessions.start)))
      (should (string-match-p "failed at terminal: its terminal ended" said))))
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets '((quiet :configuration "shell" :detached t)
                                     (loud :configuration "shell"))
            answers '("quiet"))
      (cl-letf (((symbol-function 'goblins--require-ghostel)
                 (lambda () (user-error "No Ghostel"))))
        (goblins-launch)
        (should (equal (goblins-test--methods calls) '(sessions.start)))
        (setq answers '("loud"))
        (should-error (goblins-launch) :type 'user-error)
        (should (= 1 (length calls)))))))

;;;; A raid preset's asked name

(ert-deftest goblins-launch-asks-for-the-name-of-a-raid-without-one ()
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets
            '((Team :members ((:role "planner" :configuration "claude")
                              (:configuration "shell" :detached t))))
            answers '("Team") raid-names '("" "Bad name" "crew"))
      (goblins-launch)
      ;; Empty and invalid input ask again; the preset's name, though no raid
      ;; name, is offered as future history only.
      (should-not raid-names)
      (should (equal raid-history '("Team" "Team" "Team")))
      (should (equal (plist-get (cdar calls) :raid) "crew"))
      (goblins-test--preset-show
       status '((:id "s1" :agent_name "auto1" :state "running"
                     :raid (:id "r1" :name "crew" :owner "s1"))))
      ;; Every member's start, and the role, use the entered name.
      (should (equal (goblins-test--methods calls)
                     '(sessions.start raids.set_role sessions.start)))
      (should (equal (plist-get (cdar calls) :raid) "crew"))
      (should (equal (plist-get (cdr (nth 1 calls)) :raid) "crew"))))
  ;; :raid nil asks as an absent :raid; an explicit :raid does not ask.
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets '((team :raid nil :members ((:configuration "claude")))
                                     (crew :raid "crew" :members ((:configuration "claude"))))
            answers '("team" "crew") raid-names '("asked"))
      (goblins-launch)
      (should (equal (plist-get (cdar calls) :raid) "asked"))
      (goblins-launch)
      (should (equal (plist-get (cdar calls) :raid) "crew"))
      (should (equal raid-history '("team")))))
  ;; C-g at the prompt launches nothing; a member refused by the checks, or an
  ;; invalid explicit :raid, is refused before the prompt.
  (dolist (case '((quit (:members ((:configuration "claude"))))
                  (user-error (:members ((:configuration "absent"))))
                  (user-error (:members ((:configuration "claude" :scope "nowhere"))))
                  (user-error (:members ((:configuration "claude" :name "Bad"))))
                  (user-error (:raid "Bad" :members ((:configuration "claude"))))))
    (goblins-test--presets
      (with-temp-buffer
        (setq goblins-launch-presets (list (cons 'team (cadr case))) answers '("team"))
        (should (eq (car (condition-case err (progn (goblins-launch) '(nothing))
                           ((quit user-error) err)))
                    (car case)))
        (should-not calls)
        (should (equal raid-history (and (eq (car case) 'quit) '("team")))))))
  ;; An entered name of an existing raid leads to the join-or-rename question.
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets '((team :members ((:configuration "claude"))))
            answers '("team") raid-names '("crew") joins '(t))
      (goblins-test--preset-show status nil '((:id "r0" :name "crew" :owner "s0")))
      (goblins-launch)
      (should-not joins)
      (should (equal (plist-get (cdar calls) :raid) "crew")))))

;;;; Which members a preset shows

(defun goblins-test--show-team (show &rest focus)
  "A raid preset with :show SHOW: planner, reviewer and a detached tester.
FOCUS, if given, is the index of the member with :focus t."
  (let ((members (list (list :role "planner" :configuration "claude")
                       (list :role "reviewer" :configuration "shell")
                       (list :role "tester" :configuration "shell" :detached t))))
    (when focus
      (setf (nth (car focus) members) (append (nth (car focus) members) '(:focus t))))
    `((team :raid "team" ,@(and show (list :show show)) :members ,members))))

(defun goblins-test--show-running (status count)
  "Publish the first COUNT members of a raid team as running."
  (goblins-test--preset-show
   status
   (cl-loop for i from 1 to count
            collect (list :id (format "s%d" i) :agent_name (format "auto%d" i)
                          :state "running" :raid '(:id "r1" :name "team" :owner "s1")))))

;;; Dev shells of preset members.

(ert-deftest goblins-dev-shell-resolution-order ()
  ;; always, never and a flake are fixed; then the project; then the member;
  ;; then ask.
  (dolist (case '((always none always) (never t never) ("../x#dev" ask "../x#dev")
                  (t none none) (none t t) (ask t t) (nil none none)
                  (t nil t) (none nil none) (ask nil ask) (nil nil ask)
                  (nil ask ask) (none ask ask)))
    (should (equal (goblins--resolve-dev-shell (nth 0 case) (nth 1 case)) (nth 2 case))))
  (dolist (value '(nil t none ask))
    (should (eq (goblins--project-dev-shell value) value)))
  (dolist (value '(always never "." yes))
    (should-error (goblins--project-dev-shell value) :type 'user-error))
  (dolist (value '(nil t none ask always never "flake#dev" "." "/src/app#a_b-c+d'e" ""))
    (should (goblins--preset-plan 'solo (list :configuration "claude" :dev-shell value))))
  ;; References the daemon would refuse are refused before anything starts.
  (dolist (value '(yes 1 (t) "./sub#" "./sub#two words" "a#b#c" "a?b" "a#b.c"))
    (should-error (goblins--preset-plan 'solo (list :configuration "claude" :dev-shell value))
                  :type 'user-error)))

(ert-deftest goblins-dev-shell-flakes-are-on-the-launch-machine ()
  (let (probed)
    (cl-letf (((symbol-function 'file-regular-p) (lambda (file) (push file probed) t)))
      ;; An absolute path is on the daemon's machine: checked there and sent
      ;; as a path there.
      (should (equal (goblins--dev-shell-parameter "/ssh:buildbox:/work/" "/src/flake#dev")
                     "/src/flake#dev"))
      (should (equal probed '("/ssh:buildbox:/src/flake/flake.nix")))
      (setq probed nil)
      (should (equal (goblins--dev-shell-parameter "/ssh:buildbox:/work/" "sub") "/work/sub"))
      (should (equal probed '("/ssh:buildbox:/work/sub/flake.nix")))
      (setq probed nil)
      (should (equal (goblins--dev-shell-parameter "/work/" "/src/flake") "/src/flake"))
      (should (equal probed '("/src/flake/flake.nix")))
      ;; A remote path on the same machine, whatever the method, is that path.
      (should (equal (goblins--dev-shell-parameter "/ssh:buildbox:/work/" "/scp:buildbox:/src/flake")
                     "/src/flake"))
      ;; One on another machine is refused, before anything is asked.
      (setq probed nil)
      (dolist (directory '("/ssh:buildbox:/work/" "/work/"))
        (should-error (goblins--dev-shell-parameter directory "/ssh:other:/src/flake")
                      :type 'user-error)
        (should-error (goblins--preset-dev-shells
                       directory '((:configuration "claude")
                                   (:configuration "claude" :dev-shell "/ssh:other:/src/flake#dev"))
                       '(:nix nil) nil)
                      :type 'user-error))
      (should-not probed))))

(defconst goblins-test--dev-shell-members
  '((:configuration "claude" :detached t)
    (:configuration "claude" :detached t :dev-shell none)
    (:configuration "claude" :detached t :dev-shell always)
    (:configuration "claude" :detached t :dev-shell "sub#dev")
    (:configuration "claude" :detached t :dev-shell "missing")
    (:configuration "shell" :detached t :dev-shell always)
    (:configuration "claude" :detached t :dev-shell ask)
    (:configuration "claude" :detached t :dev-shell never)
    (:configuration "claude" :detached t :dev-shell t))
  "Members with every kind of dev shell; shell has allowNix in these tests.")

(ert-deftest goblins-launch-resolves-each-members-dev-shell ()
  (goblins-test--presets
    (let* ((root (file-name-as-directory (file-truename (make-temp-file "goblins-project" t))))
           (flake (directory-file-name root))
           (sub (concat (expand-file-name "sub" root) "#dev"))
           (goblins-launch-presets `((crew :raid "crew" :members ,goblins-test--dev-shell-members)))
           questions messages)
      (cl-letf (((symbol-function 'goblins--launch-directory) (lambda () root))
                ((symbol-function 'goblins--project-values)
                 (lambda (directory variables)
                   (should (equal directory root))
                   (setq project-reads (1+ project-reads))
                   (mapcar (lambda (variable)
                             (cons variable (alist-get variable project-values)))
                           variables)))
                ((symbol-function 'goblins--configurations)
                 (lambda (_) (plist-put (copy-sequence goblins-test--launch-configs)
                                        :nix '("shell"))))
                ((symbol-function 'y-or-n-p)
                 (lambda (prompt) (push prompt questions) (pop joins)))
                ((symbol-function 'message)
                 (lambda (format &rest arguments)
                   (push (apply #'format-message format arguments) messages))))
        (cl-flet ((launch (project answer)
                    ;; Launch every member and return their dev_shell
                    ;; parameters, in order.
                    (setq calls nil questions nil messages nil joins (list answer)
                          project-values `((goblins-project-launch-preset . crew)
                                           (goblins-project-dev-shell . ,project)))
                    (let ((base count))
                      (with-temp-buffer (goblins-launch))
                      ;; Each member runs once started, so the next one starts.
                      (dotimes (_ (length goblins-test--dev-shell-members))
                        (goblins-test--preset-show
                         status
                         (cl-loop for n from (1+ base) to count
                                  collect (list :id (format "s%d" n) :state "running"
                                                :agent_name (format "auto%d" n)
                                                :raid (list :id (format "r%d" base) :name "crew"
                                                            :owner (format "s%d" (1+ base))))))))
                    (mapcar (lambda (call) (plist-get (cdr call) :dev_shell))
                            (reverse (cl-remove-if-not
                                      (lambda (call) (eq (car call) 'sessions.start))
                                      calls)))))
          (unwind-protect
              (progn
                (make-directory (expand-file-name "sub" root))
                (write-region "{}" nil (expand-file-name "flake.nix" root))
                (write-region "{}" nil (expand-file-name "sub/flake.nix" root))
                ;; Unset: one question for every member on ask, yes.
                (setq project-reads 0)
                (should (equal (launch nil t)
                               (list flake nil flake sub nil nil flake nil flake)))
                ;; Every project value comes from one read.
                (should (= project-reads 1))
                (should (equal questions
                               (list (format "Use %s as the dev shell? "
                                             (abbreviate-file-name
                                              (expand-file-name "flake.nix" root))))))
                ;; A missing flake launches that member without a dev shell.
                (should (member (format "Preset crew: member 5 (claude): no flake.nix in %s; launching without a dev shell"
                                        (abbreviate-file-name (expand-file-name "missing" root)))
                                messages))
                ;; The answer no applies to every member on ask.
                (should (equal (launch nil nil)
                               (list nil nil flake sub nil nil nil nil flake)))
                (should (equal (length questions) 1))
                ;; The project's value replaces t, none and ask only.
                (should (equal (launch 'none t)
                               (list nil nil flake sub nil nil nil nil nil)))
                (should-not questions)
                (should (equal (launch t nil)
                               (list flake flake flake sub nil nil flake nil flake)))
                (should-not questions)
                (should (equal (launch 'ask nil)
                               (list nil nil flake sub nil nil nil nil nil)))
                (should (equal (length questions) 1))
                ;; Without a flake.nix nothing is asked: members on ask get no
                ;; dev shell, and t and always members say they have none.
                (delete-file (expand-file-name "flake.nix" root))
                (should (equal (launch nil t)
                               (list nil nil nil sub nil nil nil nil nil)))
                (should-not questions)
                ;; A directory named flake.nix is no flake.
                (make-directory (expand-file-name "flake.nix" root))
                (should (equal (launch nil t)
                               (list nil nil nil sub nil nil nil nil nil)))
                (should-not questions)
                (dolist (index '(3 9))
                  (should (member (format "Preset crew: member %d (claude): no flake.nix in %s; launching without a dev shell"
                                          index (abbreviate-file-name flake))
                                  messages))))
            (delete-directory root t)))))))

(ert-deftest goblins-launch-refuses-an-invalid-project-dev-shell ()
  (goblins-test--presets
    (with-temp-buffer
      (dolist (value '(always never "." yes))
        (setq project-values `((goblins-project-launch-preset . solo)
                               (goblins-project-dev-shell . ,value)))
        (should (equal (cadr (should-error (goblins-launch) :type 'user-error))
                       (format "goblins-project-dev-shell is t, none or ask, not %S" value)))
        (should-not calls)))))

(ert-deftest goblins-launch-shows-the-members-show-asks-for ()
  ;; DISPLAY records the sessions it shows and puts each in the selected window.
  ;; A focus terminal still shown is only selected, not displayed again.
  (dolist (case '((one (s1) (s2) (s1))
                  (nil (s1) (s2) (s1))
                  (all (s1 s2) () (s1 s2 s1))
                  (none () (s1 s2) ())))
    (goblins-test--presets
      (with-temp-buffer
        (let* ((displayed nil)
               (display (lambda (buffer)
                          (push (car (rassq buffer terminals)) displayed)
                          (set-window-buffer (selected-window) buffer))))
          (setq goblins-launch-presets (goblins-test--show-team (car case))
                answers '("team")
                goblins--last-goblin '("/tmp/goblins-test" . "s0")
                goblins--previous-goblin nil)
          (goblins-launch nil display)
          (goblins-test--show-running status 1)
          (goblins-test--show-running status 2)
          ;; Displayed as they open; the detached tester gets no terminal.
          (should (equal (reverse opened) '("s1" "s2")))
          (should (equal (mapcar #'intern (reverse displayed)) (nth 1 case)))
          (should (equal (mapcar #'intern (reverse hidden)) (nth 2 case)))
          (goblins-test--show-running status 3)
          ;; The summary names the members whose terminals are hidden.
          (should (equal said
                         (concat "Preset team: launched auto1, auto2, auto3"
                                 (if hidden
                                     (format "; terminals of %s are hidden"
                                             (mapconcat (lambda (s) (concat "auto" (substring s 1)))
                                                        (reverse hidden) ", "))
                                   ""))))
          ;; Once every member runs, the focus member is shown again and selected.
          (should (equal (mapcar #'intern (reverse displayed)) (nth 3 case)))
          (pcase (car case)
            ('none
             ;; Nothing changes, not even the selected goblin.
             (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s0")))
             (should-not goblins--previous-goblin))
            ('all
             (should (eq (window-buffer) (terminal-of "s1")))
             (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s1")))
             (should (equal goblins--previous-goblin '("/tmp/goblins-test" . "s2"))))
            (_
             ;; The hidden reviewer never became the selected or previous goblin.
             (should (eq (window-buffer) (terminal-of "s1")))
             (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s1")))
             (should (equal goblins--previous-goblin '("/tmp/goblins-test" . "s0"))))))))))

(ert-deftest goblins-launch-shows-a-later-focus-member-when-it-opens ()
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets (goblins-test--show-team 'one 1)
            answers '("team")
            goblins--last-goblin '("/tmp/goblins-test" . "s0"))
      (goblins-launch)
      ;; The planner attaches hidden and selects nothing.
      (should (equal hidden '("s1")))
      (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s0")))
      (goblins-test--show-running status 1)
      ;; The reviewer is shown as soon as its terminal opens.
      (should (eq (window-buffer) (terminal-of "s2")))
      (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s2")))
      (goblins-test--show-running status 3)
      (should (string-match-p "terminals of auto1 are hidden" said))
      (should (eq (window-buffer) (terminal-of "s2")))))
  ;; A sequence that stops before the focus member shows and selects nothing.
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets (goblins-test--show-team 'one 1)
            answers '("team")
            goblins--last-goblin '("/tmp/goblins-test" . "s0"))
      (let ((before (window-buffer)))
        (goblins-launch)
        (goblins-test--preset-show status '((:id "s1" :agent_name "auto1" :state "failed")))
        (should (equal (goblins-test--methods calls) '(sessions.start)))
        (should (eq (window-buffer) before))
        (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s0"))))))
  ;; Every member detached: nothing is displayed and no workspace opens.
  (goblins-test--presets
    (with-temp-buffer
      (setq goblins-launch-presets
            '((team :raid "team" :show workspace :members ((:configuration "shell" :detached t))))
            answers '("team"))
      (cl-letf (((symbol-function 'goblins--preset-show-in-workspace)
                 (lambda (&rest _) (error "No workspace expected"))))
        (goblins-launch)
        (goblins-test--preset-show
         status '((:id "s1" :agent_name "auto1" :state "running"
                       :raid (:id "r1" :name "team" :owner "s1"))))
        (should (string-match-p "launched auto1\\'" said))
        (should-not opened)))))

(ert-deftest goblins-launch-reports-a-final-display-that-fails-or-shows-nothing ()
  (dolist (failing '(nothing error))
    (goblins-test--presets
      (with-temp-buffer
        (let* ((count-displays 0)
               ;; Shows no window; the error comes from the final display.
               (display (lambda (_buffer)
                          (when (and (= (cl-incf count-displays) 3) (eq failing 'error))
                            (error "No room")))))
          (setq goblins-launch-presets (goblins-test--show-team 'all)
                answers '("team"))
          (goblins-launch nil display)
          (goblins-test--show-running status 1)
          (goblins-test--show-running status 2)
          (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s2")))
          (let ((window (selected-window)))
            (goblins-test--show-running status 3)
            (should (= count-displays 3))
            ;; The selection is unchanged, and an error follows the summary.
            (should (eq (selected-window) window))
            (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s2")))
            (should (equal goblins--previous-goblin '("/tmp/goblins-test" . "s1")))
            (should (equal said (if (eq failing 'error)
                                    "Preset team: showing auto1 failed: No room"
                                  "Preset team: launched auto1, auto2, auto3")))))))))

(ert-deftest goblins-launch-shows-the-focus-member-in-the-workspace ()
  (goblins-test--presets
    (with-temp-buffer
      (let (shown)
        (cl-letf (((symbol-function 'goblins--preset-show-in-workspace)
                   (lambda (source session)
                     (should (eq source status))
                     ;; Registered before it is shown.
                     (should (member session opened))
                     (push session shown)
                     (set-window-buffer (selected-window) (terminal-of session))
                     (goblins--note-selected (cons "/tmp/goblins-test" session)))))
          (setq goblins-launch-presets (goblins-test--show-team 'workspace)
                answers '("team"))
          (goblins-launch)
          ;; Attached hidden, then shown in the workspace.
          (should (equal hidden '("s1")))
          (should (equal shown '("s1")))
          (goblins-test--show-running status 2)
          (should (equal hidden '("s2" "s1")))
          (should (equal shown '("s1")))
          (goblins-test--show-running status 3)
          (should (equal shown '("s1")))
          (should (string-match-p "terminals of auto2 are hidden" said))
          (should (eq (window-buffer) (terminal-of "s1")))
          (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s1")))
          ;; A wrong-raid first attempt is followed by a new one, shown alike.
          (setq shown nil hidden nil opened nil calls nil
                goblins-launch-presets (goblins-test--show-team 'workspace)
                answers '("team"))
          (goblins-test--preset-show status nil)
          (goblins-launch)
          (setq joins '(nil) answers '("crew"))
          (goblins-test--preset-show
           status '((:id "s4" :agent_name "auto4" :state "running"
                         :raid (:id "rx" :name "team" :owner "s9")))
           '((:id "rx" :name "team" :owner "s9")))
          (should (equal (goblins-test--methods calls)
                         '(sessions.start sessions.stop sessions.start)))
          (should (equal shown '("s5" "s4"))))
        ;; A failing workspace counts as a failing terminal: stopped, nothing more.
        (setq shown nil calls nil answers '("team"))
        (goblins-test--preset-show status nil)
        (cl-letf (((symbol-function 'goblins--preset-show-in-workspace)
                   (lambda (&rest _) (error "No frame"))))
          (goblins-launch))
        (should (equal (goblins-test--methods calls) '(sessions.start sessions.stop)))
        (should (string-match-p "failed at start: its terminal failed: No frame" said))
        (should-not (buffer-live-p (terminal-of "s6")))))))

(ert-deftest goblins-launch-all-in-the-workspace-reselects-the-focus-member ()
  (goblins-test--workspace (list (goblins-test--session "s0" :cwd "/p"))
    (goblins-test--presets
      (with-temp-buffer
        (setq goblins-launch-presets (goblins-test--show-team 'all)
              answers '("team"))
        (goblins--display-new-agent (terminal "s0"))
        (setq goblins--last-goblin '("/tmp/goblins-test" . "s0"))
        (goblins-launch)
        (goblins-test--show-running status 1)
        (goblins-test--show-running status 2)
        ;; The reviewer replaced the planner beside the sidebar.
        (should (equal (goblins-test--layout) (list (terminal-of "s2"))))
        (goblins-test--show-running status 3)
        (should (equal (goblins-test--layout) (list (terminal-of "s1"))))
        (should (eq (window-buffer) (terminal-of "s1")))
        (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s1")))
        (should (equal goblins--previous-goblin '("/tmp/goblins-test" . "s2")))))))

(ert-deftest goblins-launch-keeps-windows-opened-beside-a-shown-focus-member ()
  (goblins-test--workspace (list (goblins-test--session "s0" :cwd "/p"))
    (goblins-test--presets
      (with-temp-buffer
        (let ((notes (generate-new-buffer " *notes*"))
              (split-width-threshold 20))
          (unwind-protect
              (progn
                (setq goblins-launch-presets (goblins-test--show-team 'one)
                      answers '("team"))
                (goblins-launch)
                (should (equal (goblins-test--layout) (list (terminal-of "s1"))))
                ;; A window opened beside the focus member while others start.
                (goblins--display-right notes)
                (goblins-test--show-running status 1)
                (goblins-test--show-running status 3)
                (should (equal (goblins-test--layout) (list (terminal-of "s1") notes)))
                (should (eq (window-buffer) (terminal-of "s1")))
                (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s1"))))
            (kill-buffer notes)))))))

(ert-deftest goblins-preset-workspace-sources-and-shows-the-launch-daemons-sidebar ()
  (goblins-test--workspace (list (goblins-test--session "session-a" :cwd "/p")
                                 (goblins-test--session "session-b" :cwd "/p"))
    (let ((other (generate-new-buffer " *goblins test other daemon*"))
          (sidebar-window (lambda () (get-buffer-window goblins--sidebar-buffer-name))))
      (unwind-protect
          (progn
            (terminal "session-b")
            (goblins--display-new-agent (terminal "session-a"))
            (setq goblins--last-goblin '("/tmp/goblins-test" . "session-a"))
            (with-current-buffer other
              (goblins-status-mode)
              (setq goblins--directory "/tmp/goblins-other"))
            ;; Hidden, and sourced from another daemon.
            (with-current-buffer sidebar (setq goblins--sidebar-source other))
            (delete-window (funcall sidebar-window))
            (should (goblins--in-workspace-p))
            (goblins--preset-show-in-workspace source "session-b")
            (should (funcall sidebar-window))
            (should (eq (buffer-local-value 'goblins--sidebar-source sidebar) source))
            (should (equal (goblins-test--layout) (list (terminal "session-b"))))
            (should (eq (window-buffer) (terminal "session-b")))
            (should (equal goblins--last-goblin '("/tmp/goblins-test" . "session-b")))
            ;; Shown, but sourced elsewhere: sourced from the launch daemon.
            (with-current-buffer sidebar (setq goblins--sidebar-source other))
            (goblins--preset-show-in-workspace source "session-a")
            (should (eq (buffer-local-value 'goblins--sidebar-source sidebar) source))
            (should (eq (window-buffer) (terminal "session-a"))))
        (kill-buffer other)))))

(ert-deftest goblins-open-terminal-can-attach-hidden ()
  (goblins-test--buffer
    (let ((goblins--terminal-buffers (make-hash-table :test #'equal))
          (goblins--last-goblin '("/tmp/goblins-test" . "s0"))
          (goblins--previous-goblin '("/tmp/goblins-test" . "s9"))
          (displayed nil) buffer)
      (cl-letf (((symbol-function 'goblins--require-ghostel) #'ignore)
                ((symbol-function 'ghostel-exec) #'ignore))
        (unwind-protect
            (progn
              (setq buffer (goblins--open-terminal "s1" "snikk" "/p/"
                                                   (lambda (b) (push b displayed)) t))
              ;; Registered but neither shown nor selected.
              (should (eq (gethash '("/tmp/goblins-test" "daemon-a" "s1")
                                   goblins--terminal-buffers)
                          buffer))
              (should-not displayed)
              ;; Its buffer closes when the terminal detaches.
              (should (memq #'goblins--terminal-exited
                            (buffer-local-value 'ghostel-exit-functions buffer)))
              (should (equal goblins--last-goblin '("/tmp/goblins-test" . "s0")))
              (should (equal goblins--previous-goblin '("/tmp/goblins-test" . "s9"))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

;;;; The status buffer's overview (docs/specs/EMACS-DASHBOARD.org)

(defun goblins-test--header ()
  "This status buffer's header line as plain text, as it displays."
  (string-replace "%%" "%" (substring-no-properties header-line-format)))

(ert-deftest goblins-status-header-counts-what-matters ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions [(:id "a" :agent_name "a" :name "shell" :state "running" :agent_state "working")
                           (:id "b" :agent_name "b" :name "shell" :state "running" :agent_state "working")
                           (:id "c" :agent_name "c" :name "shell" :state "running" :agent_state "waiting-input")
                           (:id "d" :agent_name "d" :name "shell" :state "running" :agent_state "idle"
                            :ports [(:direction "forward" :host_address "0.0.0.0" :host_port 8080
                                     :goblin_port 3000 :spec "0.0.0.0:8080:3000")])]
                :permissions (vector (goblins-test--request "r1") (goblins-test--request "r2"))))
    (goblins--render)
    (let ((header (goblins-test--header)))
      (should (string-match-p "\\` Goblins  local  state /tmp/goblins-test" header))
      (should (string-match-p "● 2 working   ◐ 1 needs input   ◆ 2 requests   ⚠ 1 exposed port\\'"
                              header)))
    ;; A count of zero is left out.
    (setq goblins--snapshot
          (list :sessions [(:id "a" :agent_name "a" :name "shell" :state "running"
                            :agent_state "waiting-approval")]
                :permissions []))
    (goblins--render)
    (should (string-match-p "◐ 1 needs input\\'" (goblins-test--header)))
    (should-not (string-match-p "working\\|request\\|exposed" (goblins-test--header)))
    ;; A running goblin with nothing to count shows no counts.
    (setq goblins--snapshot (list :sessions [(:id "a" :agent_name "a" :name "shell" :state "running"
                                              :agent_state "idle")]
                                  :permissions []))
    (goblins--render)
    (should (string-match-p "/tmp/goblins-test *\\'" (goblins-test--header)))
    ;; Nothing running, and no connection.
    (setq goblins--snapshot (list :sessions [(:id "a" :agent_name "a" :name "shell" :state "stopped")]
                                  :permissions []))
    (goblins--render)
    (should (string-match-p "no goblins running\\'" (goblins-test--header)))
    (setq goblins--subscription nil)
    (goblins--render)
    (should (string-match-p "✖ server not running\\'" (goblins-test--header)))))

(ert-deftest goblins-status-header-abbreviates-the-state-directory ()
  (goblins-test--buffer
    (setq goblins--directory (expand-file-name "goblins-state" "~"))
    (goblins--render)
    (should (string-match-p "state ~/goblins-state" (goblins-test--header)))
    ;; A % in a path is shown, not read as a mode line construct.
    (setq goblins--directory "/tmp/100%")
    (goblins--render)
    (should (string-match-p "state /tmp/100%" (goblins-test--header)))
    ;; Key hints moved to the end of the buffer.
    (should-not (string-match-p "RET open" (goblins-test--header)))
    (should (string-match-p "R run   RET open   = details.*q quit\n\\'" (buffer-string)))))

(ert-deftest goblins-status-messaging-warnings-come-first ()
  (dolist (case '(((:audit_failed t :raid_audit_failed :false) . "\\`Messaging stopped")
                  ((:audit_failed :false :raid_audit_failed t) . "\\`Raid messages stopped")
                  ((:audit_failed t :raid_audit_failed t) . "\\`Messaging stopped")
                  ((:audit_failed :false :raid_audit_failed :false) . nil)))
    (goblins-test--buffer
      (setq goblins--notice "Connected")
      (plist-put goblins--snapshot :messaging (car case))
      (goblins--render)
      (if (cdr case)
          (should (string-match-p (cdr case) (buffer-string)))
        (should-not (string-match-p "stopped" (buffer-string)))))))

(ert-deftest goblins-status-activity-has-a-word-glyph-and-face ()
  (dolist (case '(("running" "working" "working" "●" goblins-status-working)
                  ("running" "waiting-input" "needs input" "◐" goblins-status-input)
                  ("running" "waiting-approval" "needs approval" "◆" goblins-status-approval)
                  ("running" "idle" "idle" "○" goblins-status-quiet)
                  ("running" "unknown" "running" "·" goblins-status-quiet)
                  ("running" nil "running" "·" goblins-status-quiet)
                  ("starting" nil "starting" "◌" goblins-status-transition)
                  ("stopping" "working" "stopping" "◌" goblins-status-transition)
                  ("failed" nil "failed" "✖" goblins-status-failed)
                  ("stopped" nil "stopped" "■" goblins-status-quiet)))
    (pcase-let ((`(,state ,agent ,word ,glyph ,face) case))
      (should (equal (goblins--activity (list :state state :agent_state agent))
                     (list word glyph face)))
      ;; The row carries both, in the activity's face.
      (goblins-test--buffer
        (setq goblins--snapshot
              (list :sessions (vector (list :id "s" :agent_name "snikk" :name "shell"
                                            :state state :agent_state agent))
                    :permissions []))
        (goblins--render)
        (goblins-test--goto-agent "s")
        (let ((row (buffer-substring (line-beginning-position) (line-end-position))))
          (should (string-match (format "\\`  %s +› +snikk .*  %s\\(  \\|\\'\\)"
                                        (regexp-quote glyph) word)
                                row))
          (should (eq (get-text-property 2 'font-lock-face row) face))
          (should (eq (get-text-property (match-beginning 1) 'font-lock-face
                                         (substring row 0 (match-beginning 1)))
                      nil))
          (should (eq (get-text-property (- (match-beginning 1) 1) 'font-lock-face row) face)))))))

(ert-deftest goblins-status-rows-show-options-location-and-badges ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions
                [(:id "a" :agent_name "rukk" :name "goblins-claude" :state "running" :agent_state "working"
                  :options (:model "opus" :effort "high") :scope "work" :inbox 2
                  :cwd "/p/api"
                  :selected_directory (:label "fix-auth" :path "/wt/api/fix-auth")
                  :ports [(:direction "forward" :host_address "127.0.0.1" :host_port 3000
                           :goblin_port 3000 :spec "3000")])
                 ;; It left its worktree: its checkout, never the stale cwd.
                 (:id "b" :agent_name "gnask" :name "shell" :state "running" :agent_state "idle"
                  :cwd "/wt/api/old" :selected_directory (:path "/p/api" :label nil) :options nil :scope nil)]
                :permissions (vector (list :id "r1" :session "b" :agent_name "gnask" :kind "port"
                                           :package "5173" :state "pending" :approval "t"))))
    (goblins--render)
    (goblins-test--goto-agent "a")
    (let ((row (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
      (should (string-match-p "rukk +— +goblins-claude +opus · high +working +work +/wt/api/fix-auth ⎇ fix-auth +✉ 2  ⇄ 3000\\'"
                              row)))
    (goblins-test--goto-agent "b")
    (let ((row (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
      (should (string-match-p "gnask +— +shell +idle +— +/p/api +◆ port\\'" row))
      (should-not (string-match-p "/wt/api/old" row)))
    ;; The time in its activity is in its details.
    (plist-put (aref (plist-get goblins--snapshot :sessions) 0)
               :agent_state_since (* 1000 (- (float-time) 300)))
    (goblins--render)
    (goblins-test--goto-agent "a")
    (goblins-details)
    (should (string-match-p "Activity: +working for 5m0[0-9]s" (buffer-string)))))

(ert-deftest goblins-status-the-name-at-point-is-bold ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions [(:id "session-a" :agent_name "snikk" :name "shell" :state "running")]
                :permissions (vector (goblins-test--request "a"))))
    (goblins--render)
    (goblins-test--goto-agent "session-a")
    (goblins--status-highlight-name)
    (should (overlayp goblins--name-overlay))
    (should (equal (buffer-substring-no-properties (overlay-start goblins--name-overlay)
                                                   (overlay-end goblins--name-overlay))
                   "snikk"))
    (should (eq (overlay-get goblins--name-overlay 'face) 'bold))
    (goblins-test--goto "a")
    (goblins--status-highlight-name)
    (should-not (overlay-buffer goblins--name-overlay))))

(ert-deftest goblins-status-rows-line-up-when-a-cell-is-empty ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions [(:id "a" :agent_name "rukk" :name "claude" :state "running"
                            :agent_state "working" :cwd "/p" :options (:model "opus"))
                           (:id "b" :agent_name "klug" :name "codex" :state "running"
                            :agent_state "idle" :cwd "/p")]
                :permissions []))
    (goblins--render)
    ;; An empty options cell keeps its width, so the activity columns align.
    (let ((column (lambda (word)
                    (goto-char (point-min))
                    (re-search-forward word)
                    (- (match-beginning 0) (line-beginning-position)))))
      (should (= (funcall column "working") (funcall column "idle")))
      ;; A narrow window sizes columns to their values, so the location
      ;; stays in view; a wide one lines rows up in the mockup's columns.
      (should (< (funcall column "/p$") 60))
      (cl-letf (((symbol-function 'goblins--status-wide-p) #'always))
        (goblins--render)
        (should (= (funcall column "working") (funcall column "idle")))
        (should (= (funcall column "/p$") 82))))))

(ert-deftest goblins-status-groups-goblins-as-the-sidebar-does ()
  (goblins-test--buffer
    (setq goblins--notice "Connected"
          goblins--snapshot
          (list :sessions
                [(:id "o" :agent_name "rukk" :name "shell" :state "running" :cwd "/p/goblins"
                  :raid (:id "r1" :name "polish" :role "planner" :owner "o" :paused :false))
                 (:id "m" :agent_name "review" :name "shell" :state "running" :cwd "/p/goblins"
                  :raid (:id "r1" :name "polish" :role "reviewer" :owner "o" :paused :false))
                 (:id "x" :agent_name "gnask" :name "shell" :state "running" :cwd "/p/api"
                  :raid (:id "r2" :name "api-fix" :role nil :owner nil :paused t))
                 (:id "y" :agent_name "brakk" :name "shell" :state "running" :cwd "/p/web"
                  :raid (:id "r2" :name "api-fix" :role nil :owner nil :paused t))
                 (:id "z" :agent_name "tusse" :name "shell" :state "running" :cwd "/p/billing")
                 (:id "w" :agent_name "vrask" :name "shell" :state "running"
                  :cwd "/p/billing/sub" :selected_directory (:path "/p/billing" :label nil))]
                :raids [(:id "r1" :name "polish" :owner "o" :paused :false
                         :members [(:id "o") (:id "m")])
                        (:id "r2" :name "api-fix" :owner nil :paused t
                         :members [(:id "x") (:id "y")])]
                :permissions []))
    (goblins--render)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      ;; Raids first by name, then goblins in no raid by directory.  A raid
      ;; in one directory names it on its heading; one spread over several
      ;; has a subgroup per directory.
      (should (string-match-p
               (concat "\\`Raid api-fix  ⏸ paused  2 members\n"
                       "  /p/api\n  .*gnask.*\n"
                       "  /p/web\n  .*brakk.*\n\n"
                       "Raid polish  owner rukk · 2 members · /p/goblins\n"
                       "  .*rukk +planner.*\n  .*review +reviewer.*\n\n"
                       "/p/billing  no raid\n  .*tusse.*\n  .*vrask.*\n")
               text)))
    ;; The same groups as the sidebar's.
    (should (equal (mapcar (lambda (g) (cons (car g) (mapcar #'car (cddr g))))
                           (goblins--sidebar-groups (append (plist-get goblins--snapshot :sessions) nil)))
                   '(("r2" "/p/api" "/p/web") ("r1" "/p/goblins") (nil "/p/billing"))))))

(ert-deftest goblins-status-needs-you-lists-requests-and-paused-raids ()
  (goblins-test--buffer
    (let ((created (- (truncate (float-time)) 120)))
      (setq goblins--snapshot
            (list :sessions [(:id "session-a" :agent_name "snikk" :name "shell" :state "running")]
                  :permissions
                  (vector (append (goblins-test--request "r1") (list :created_at created))
                          '(:id "r2" :session "session-a" :agent_name "snikk" :kind "host-command"
                            :package "just test" :state "pending" :approval "t")
                          '(:id "r3" :session "session-a" :agent_name "snikk" :kind "raid-owner"
                            :package "crew" :state "pending" :approval "t" :reason "the owner stopped"
                            :preview (:raid "r9" :name "crew" :former_owner (:id "g" :agent_name "skarn")))
                          '(:id "r5" :session "g" :agent_name "g" :kind "raid-owner"
                            :package "band" :state "pending" :approval "t"
                            :reason "the owner was removed by the host"
                            :preview (:raid "r8" :name "band" :former_owner nil))
                          (goblins-test--request "r4" "approved"))))
      (goblins--render)
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-match-p
                 (concat "Needs you (4)   a accept  d deny  RET review\n"
                         "  ◆ snikk  packages  hello +2m\n"
                         "  ◆ snikk  host      just test\n"
                         "  ⏸ crew   raid      paused: owner skarn stopped  o choose owner\n"
                         "  ⏸ band   raid      paused: the owner was removed by the host  o choose owner\n")
                 text))
        ;; Only a request that says when it was made shows an age.
        (should-not (string-match-p "just test +[0-9<]" text)))
      ;; o on the paused raid chooses its owner; elsewhere it refuses.
      (let (picked)
        (cl-letf (((symbol-function 'goblins-raid-owner-pick)
                   (lambda (_source record) (setq picked (plist-get record :id)))))
          (goblins-test--goto "r3")
          (call-interactively (key-binding (kbd "o")))
          (should (equal picked "r3"))
          (goblins-test--goto "r1")
          (should-error (goblins-choose-owner) :type 'user-error)))
      ;; Hidden when nothing is pending.
      (setq goblins--snapshot (list :sessions [(:id "session-a" :agent_name "snikk" :name "shell"
                                                :state "running")]
                                    :permissions (vector (goblins-test--request "r4" "approved"))))
      (goblins--render)
      (should-not (string-match-p "Needs you" (buffer-string)))
      (should (string-match-p "Recent requests (1)" (buffer-string))))))

(ert-deftest goblins-status-server-section-shows-what-the-server-reports ()
  (goblins-test--buffer
    (setq goblins--server-status
          '(:instance "daemon-a" :state "running" :sessions 1 :manifest "/nix/store/x-manifest.json"
            :worktrees_directory "/w/trees"
            :history (:directory "/h" :owner t :keep 100 :recording t)))
    (goblins--render)
    (let ((server (magit-get-section '((goblins-section . server) (goblins-section . root)))))
      (should (oref server hidden))
      (let ((text (buffer-substring-no-properties (oref server start) (oref server end))))
        (should (string-match-p "state +/tmp/goblins-test" text))
        (should (string-match-p "manifest +/nix/store/x-manifest.json" text))
        (should (string-match-p "worktrees +/w/trees" text))
        (should (string-match-p "history +/h  recording" text))))
    (setq goblins--server-status
          '(:manifest nil :worktrees_directory nil
            :history (:directory "/h" :owner :false :reason "another server records")))
    (goblins--render)
    (should (string-match-p "worktrees +off" (buffer-string)))
    (should (string-match-p "history +/h  not recording\n +another server records\n" (buffer-string)))
    ;; A long reason wraps, as the buffer truncates lines.
    (setq goblins--server-status
          (list :history (list :directory "/h" :owner :false
                               :reason (concat "goblins server (pid 6404, --state-dir /"
                                               (make-string 150 ?x) ") owns /h"))))
    (goblins--render)
    ;; Without a window it fits 100 columns; an unbroken path is split.
    (should (string-match-p (concat "not recording\n +goblins server (pid 6404, --state-dir\n"
                                    " +/x\\{83\\}\n +x\\{67\\}) owns /h\n")
                            (buffer-string)))
    (goto-char (point-min))
    (re-search-forward "not recording")
    (forward-line 1)
    (while (looking-at " ")
      (should (<= (- (line-end-position) (line-beginning-position)) 100))
      (forward-line 1))))

(ert-deftest goblins-status-a-regrouped-goblin-keeps-point ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions [(:id "a" :agent_name "rukk" :name "shell" :state "running" :cwd "/p/one")
                           (:id "b" :agent_name "gnask" :name "shell" :state "running" :cwd "/p/two")]
                :permissions []))
    (goblins--render)
    (goblins-test--goto-agent "b")
    (forward-char 4)
    (let ((column (current-column)))
      ;; Into a worktree, then into a raid: its parents change, not its row.
      (plist-put (aref (plist-get goblins--snapshot :sessions) 1)
                 :selected_directory '(:label "fix" :path "/wt/fix"))
      (goblins--render)
      (should (equal (oref (magit-current-section) value) "b"))
      (should (= (current-column) column))
      (plist-put (aref (plist-get goblins--snapshot :sessions) 1)
                 :raid '(:id "r1" :name "crew" :role nil :owner "b" :paused :false))
      (goblins--render)
      (should (equal (oref (magit-current-section) value) "b")))))

(ert-deftest goblins-status-icons-of-different-widths-keep-columns ()
  (goblins-test--buffer
    (setq goblins--snapshot
          (list :sessions [(:id "a" :agent_name "rukk" :name "shell" :state "running")
                           (:id "b" :agent_name "gnask" :name "shell" :state "running")]
                :permissions []))
    (cl-letf (((symbol-function 'goblins--agent-icon)
               (lambda (session) (if (equal (plist-get session :id) "a") "ABC" "›"))))
      (goblins--render))
    (let ((column (lambda (id)
                    (goblins-test--goto-agent id)
                    (- (text-property-any (point) (line-end-position) 'goblins-name t)
                       (line-beginning-position)))))
      (should (= (funcall column "a") (funcall column "b"))))))

(ert-deftest goblins-status-server-section-follows-the-server ()
  (goblins-test--buffer
    (let ((goblins--connection 'test) answers)
      (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                ((symbol-function 'jsonrpc-async-request)
                 (lambda (_connection method _params &rest handlers)
                   (should (eq method 'server.status))
                   (push handlers answers))))
        (goblins--fetch-server-status)
        ;; One request at a time.
        (goblins--fetch-server-status)
        (should (= 1 (length answers)))
        (funcall (plist-get (car answers) :error-fn) '(:code -32009 :message "stopping"))
        (should (string-match-p "server.status failed: stopping" (buffer-string)))
        ;; Only a launch can change the manifest shown here.
        (goblins--refresh-server-status '(:sessions [(:id "a")]) '(:sessions [(:id "a")]))
        (should (= 1 (length answers)))
        (goblins--refresh-server-status '(:sessions [(:id "a")]) '(:sessions [(:id "a") (:id "b")]))
        (should (= 2 (length answers)))
        (funcall (plist-get (car answers) :success-fn)
                 '(:manifest "/nix/store/new-manifest.json" :worktrees_directory nil :history nil))
        (should (string-match-p "manifest +/nix/store/new-manifest.json" (buffer-string)))
        (should-not (string-match-p "failed" (buffer-string)))))))

;;;; The empty and disconnected views

(defconst goblins-test--configurations-json
  "{\"configuration\":\"/nix/store/m.json\",\"names\":[\"claude\",\"shell\"],\"descriptions\":{\"claude\":\"Claude Code in a sandbox\",\"shell\":null}}")

(defconst goblins-test--history-record
  '(:id "k1" :agent_name "rukk" :configuration "claude" :cwd "/p/goblins"
    :updated 1795650000000 :running nil :selected_directory (:label "fix" :path "/wt/fix")))

(defmacro goblins-test--empty-view (history &rest body)
  "Run BODY in a status buffer whose goblins have all stopped.  HISTORY is
what `history.list' answers: a list of records, or an error plist."
  (declare (indent 1))
  `(let ((goblins-test--cli-answers
          (list (cons '("configurations") (cons t goblins-test--configurations-json))))
         (answer ,history))
     (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
               ((symbol-function 'jsonrpc-async-request)
                (lambda (_connection method _params &rest handlers)
                  (pcase method
                    ('history.list
                     (if (plist-get answer :code)
                         (funcall (plist-get handlers :error-fn) answer)
                       (funcall (plist-get handlers :success-fn)
                                (list :directory "/h" :records (vconcat answer)
                                      :truncated :json-false))))))))
       (goblins-test--buffer
         (setq goblins--notice "Connected"
               goblins--snapshot
               '(:sessions [(:id "x" :agent_name "old" :name "shell" :state "stopped")]
                 :permissions []))
         (goblins--render)
         ,@body))))

(defun goblins-test--line ()
  (buffer-substring-no-properties (line-beginning-position) (line-end-position)))

(ert-deftest goblins-status-empty-view-offers-ways-to-start ()
  (goblins-test--empty-view (list goblins-test--history-record)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p
               (concat "\\`No goblins running\n\nLaunch\n    L      launch preset\n"
                       "    R      run a goblin\n\n"
                       "Configurations (2)   RET run\n"
                       "    › claude           Claude Code in a sandbox\n    › shell\n\n"
                       "Recent conversations   RET resume   H all history\n"
                       "    › rukk     claude          /p/goblins ⎇ fix  [0-9]+[mhd]\n\n"
                       "Server   manifest, worktrees, history\n")
               text))
      ;; Right after the last live goblin exits: Server open, Stopped folded.
      (should-not (oref (magit-get-section '((goblins-section . server-empty) (goblins-section . root)))
                        hidden))
      (should (oref (magit-get-section '((goblins-section . stopped) (goblins-section . root)))
                    hidden))
      (should (string-match-p "no goblins running\\'" (goblins-test--header))))
    ;; Point starts on L launch preset, and RET there launches.
    (should (equal (goblins-test--line) "    L      launch preset"))
    (should (eq (key-binding (kbd "L")) #'goblins-launch))
    (let (called)
      (cl-letf (((symbol-function 'goblins-launch) (lambda (&rest _) (interactive) (setq called 'launch)))
                ((symbol-function 'goblins-run)
                 (lambda (&rest _) (interactive) (setq called (list 'run goblins--run-configuration))))
                ((symbol-function 'goblins-resume)
                 (lambda (source record) (setq called (list 'resume source (plist-get record :id))))))
        ;; = shows details only: it never runs a line's action.
        (call-interactively (key-binding (kbd "=")))
        (should-not called)
        (should-not goblins--details)
        (goblins-status-dwim)
        (should (eq called 'launch))
        ;; RET on a configuration runs it as R does, with it chosen.
        (re-search-forward "› claude")
        (goblins-status-dwim)
        (should (equal called '(run "claude")))
        (should-not goblins--details)
        ;; RET on a conversation resumes it from this server.
        (re-search-forward "rukk")
        (goblins-status-dwim)
        (should (equal called (list 'resume (current-buffer) "k1")))))
    ;; Point stays where it is while the view stays.
    (goto-char (point-min))
    (re-search-forward "› shell")
    (goblins--render)
    (should (string-match-p "› shell" (goblins-test--line)))))

(ert-deftest goblins-status-empty-view-reports-a-failing-history ()
  (goblins-test--empty-view '(:code -32009 :message "this server has no session history")
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p
               "Recent conversations.*\n  No history: this server has no session history (-32009)\n"
               text))
      ;; The rest of the view works as usual.
      (should (string-match-p "Configurations (2)" text))
      (should (string-match-p "L      launch preset" text)))))

(ert-deftest goblins-status-a-goblin-starting-ends-the-empty-view ()
  (goblins-test--empty-view nil
    (setq goblins--snapshot '(:sessions [(:id "x" :agent_name "old" :name "shell" :state "stopped")
                                         (:id "n" :agent_name "new" :name "shell" :state "running")]
                              :permissions []))
    (goblins--render)
    (should (string-match-p "\\`no directory  no raid\n.*new" (buffer-string)))
    (should-not (string-match-p "launch preset" (buffer-string)))))

(ert-deftest goblins-status-disconnected-view-offers-to-start-the-server ()
  (dolist (notice '("Cannot connect: no server is running; r to reconnect"
                    "Disconnected; reconnecting in 1s (r now)"))
    (let ((goblins-test--cli-answers
           (list (cons '("configurations") (cons t goblins-test--configurations-json))
                 (cons '("history" "--json")
                       (cons t (json-encode (vector '((id . "k1") (agent_name . "rukk")
                                                      (configuration . "claude") (cwd . "/p/goblins")
                                                      (updated . 1795650000000) (running)))))))))
      (goblins-test--buffer
        ;; A stopped server and a connection being retried look the same.
        (setq goblins--subscription nil goblins--snapshot nil goblins--notice notice)
        (goblins--render)
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-match-p
                   (concat "\\`Server not running\nNo server answers at /tmp/goblins-test/host.sock\n"
                           (regexp-quote notice) "\n\n"
                           "    S      start server\n    g      reconnect\n\n"
                           "Recent conversations   connect to resume\n"
                           "    › rukk     claude          /p/goblins  [0-9]+[mhd]\n\n"
                           "Server\n    state      /tmp/goblins-test\n    client     .*\n"
                           "    manifest   /nix/store/m.json\n\n\\? all actions   S start   g reconnect   q quit\n\\'")
                   text))
          (should-not (string-match-p "launch\\|worktrees\\|history " text)))
        (should (string-match-p "✖ server not running\\'" (goblins-test--header)))
        (should (equal (goblins-test--line) "    S      start server"))
        (should (eq (key-binding (kbd "S")) #'goblins-start-server))
        ;; History read offline is for information: RET resumes nothing.
        (let (resumed)
          (cl-letf (((symbol-function 'goblins-resume) (lambda (&rest _) (setq resumed t))))
            (re-search-forward "rukk")
            (goblins-status-dwim)
            (should-not resumed)
            (should-not goblins--details)))
        ;; Once a start connects, the view becomes the connected one.
        (setq goblins--subscription "s" goblins--notice "Connected"
              goblins--snapshot '(:sessions [(:id "n" :agent_name "new" :name "shell" :state "running")]
                                  :permissions []))
        (goblins--render)
        (should (string-match-p "\\`no directory  no raid\n.*new" (buffer-string)))
        (should-not (string-match-p "Server not running" (buffer-string)))))))

(ert-deftest goblins-dashboard-configuration-rpc-handles-stale-replies-and-errors ()
  (with-temp-buffer
    (setq-local goblins--connection 'connected
                goblins--features '("configurations-list"))
    (let ((status (current-buffer)) callbacks calls)
      (cl-letf (((symbol-function 'goblins--render) #'ignore)
                ((symbol-function 'goblins--dashboard-cli)
                 (lambda (args _) (should (eq status (current-buffer))) (push args calls)))
                ((symbol-function 'goblins--rpc-async)
                 (lambda (_ method _params &rest rest)
                   (should (eq method 'configurations.list))
                   (setq callbacks rest))))
        (goblins--dashboard-fetch 'connected)
        (with-temp-buffer
          (funcall (plist-get callbacks :success-fn) '(:configuration "/empty" :targets [])))
        (should (equal (plist-get goblins--dashboard-configs :configuration) "/empty"))
        (let ((old callbacks))
          (goblins--dashboard-fetch 'connected)
          (funcall (plist-get old :error-fn) '(:code -32601))
          (funcall (plist-get callbacks :error-fn) '(:code -32009 :message "broken"))
          (should (equal goblins--dashboard-configs '(:error "broken")))
          (should-not calls))
        (goblins--dashboard-fetch 'connected)
        (with-temp-buffer (funcall (plist-get callbacks :error-fn) '(:code -32601)))
        (should (equal calls '(("configurations"))))))))

(ert-deftest goblins-status-disconnected-view-waits-for-a-connection-attempt ()
  (let (asked)
    (cl-letf (((symbol-function 'goblins--dashboard-cli)
               (lambda (arguments _callback) (push arguments asked))))
      (goblins-test--buffer
        ;; The connected view reads the configurations.
        (should (equal asked '(("configurations"))))
        (setq asked nil goblins--subscription nil goblins--snapshot nil
              goblins--connection 'connecting)
        (goblins--render)
        (should-not asked)
        (setq goblins--connection nil)
        (goblins--render)
        (should (equal (sort (mapcar #'car asked) #'string<) '("configurations" "history")))
        ;; Retries keep the view: nothing is read again.
        (goblins--render)
        (should (= 2 (length asked)))))))

(ert-deftest goblins-status-a-lost-connection-shows-the-disconnected-view ()
  (goblins-test--buffer
    (plist-put goblins--snapshot :messaging '(:audit_failed t :raid_audit_failed :false))
    (goblins--render)
    (should (string-match-p "Messaging stopped" (buffer-string)))
    ;; Even from the details of a goblin of the last snapshot.
    (goblins-test--goto-agent "session-a")
    (goblins-details)
    (should goblins--details)
    (setq goblins--connection 'test)
    (cl-letf (((symbol-function 'goblins--disconnect)
               (lambda () (setq goblins--connection nil goblins--subscription nil))))
      (goblins--fail "Disconnected"))
    (should-not goblins--details)
    (should (string-prefix-p "Server not running" (buffer-string)))
    ;; Nothing of the last snapshot shows, its warnings included.
    (should-not (string-match-p "Messaging stopped\\|snikk" (buffer-string)))
    ;; L and R wait for a server; S and g are what it offers.
    (should-error (goblins-launch) :type 'user-error)
    (should-error (goblins-run) :type 'user-error)))

(ert-deftest goblins-status-disconnected-view-names-the-evil-reconnect-key ()
  (goblins-test--buffer
    (setq goblins--subscription nil goblins--snapshot nil)
    (let ((evil-local-mode t))
      (goblins--render))
    (should (string-match-p "    gr     reconnect\n" (buffer-string)))
    (should (string-match-p "S start   gr reconnect   q quit" (buffer-string)))))

(ert-deftest goblins-status-a-late-reply-never-fills-a-newer-view ()
  (let (replies)
    ;; Deliver view callbacks out of order independently of the transport queue.
    (cl-letf (((symbol-function 'goblins--rpc-async)
               (lambda (_connection method _params &rest handlers)
                 (when (eq method 'history.list) (push handlers replies)))))
      (goblins-test--buffer
        (setq goblins--notice "Connected" goblins--connection 'test
              goblins--snapshot '(:sessions [] :permissions []))
        (goblins--render)
        ;; Empty, then a goblin runs and exits before the first reply.
        (setq goblins--snapshot '(:sessions [(:id "n" :agent_name "new" :name "shell"
                                              :state "running")]
                                  :permissions []))
        (goblins--render)
        (setq goblins--snapshot '(:sessions [] :permissions []))
        (goblins--render)
        (should (= 2 (length replies)))
        (funcall (plist-get (car replies) :success-fn)
                 (list :directory "/h" :records (vector goblins-test--history-record)
                       :truncated :json-false))
        (funcall (plist-get (cadr replies) :success-fn)
                 '(:directory "/h" :records [] :truncated :json-false))
        (should (string-match-p "› rukk +claude" (buffer-string)))))))

(ert-deftest goblins-status-server-opens-in-each-view ()
  (goblins-test--buffer
    (setq goblins--subscription nil goblins--snapshot nil)
    (goblins--render)
    (magit-section-hide (magit-get-section '((goblins-section . server-disconnected)
                                             (goblins-section . root))))
    (setq goblins--subscription "s" goblins--notice "Connected"
          goblins--snapshot '(:sessions [] :permissions []))
    (goblins--render)
    (should-not (oref (magit-get-section '((goblins-section . server-empty) (goblins-section . root)))
                      hidden))))

(ert-deftest goblins-sidebar-says-a-daemon-without-a-connection-is-not-running ()
  (goblins-test--daemons
    (with-current-buffer remote
      (setq goblins--subscription nil goblins--connection nil)
      (run-hooks 'goblins-snapshot-hook))
    (should (string-match-p "^▾ ⇄ buildbox ✖ not running" (goblins-test--sidebar-plain)))))

;;;; The ? menu

(defun goblins-test--menu-command (key)
  "The command KEY runs in the ? menu."
  (let ((suffix (transient-get-suffix 'goblins-status-dispatch key)))
    (plist-get (cdr suffix) :command)))

(ert-deftest goblins-status-menu-keeps-every-binding ()
  (goblins-test--buffer
    (should (eq (key-binding (kbd "?")) #'goblins-status-dispatch))
    ;; Every key of the status buffer runs the same command from the menu.
    (dolist (key '("RET" "t" "a" "d" "TAB" "g" "R" "P" "q" "L" "H" "S" "o"))
      (should (eq (goblins-test--menu-command key) (key-binding (kbd key)))))
    ;; And it adds the goblin and raid actions the sidebar offers.
    (dolist (binding '(("e" . goblins-status-eshell) ("/" . goblins-status-dired)
                       ("f" . goblins-status-find-file) ("m" . goblins-status-messages)
                       ("I" . goblins-status-info) ("s" . goblins-status-stop)
                       ("x" . goblins-status-kill-execs) ("i" . goblins-status-invite)
                       ("n" . goblins-status-shell) ("p" . goblins-status-permissions)
                       ("v" . goblins-status-raid-page) ("D" . goblins-status-dissolve)
                       ("M" . goblins-status-all-messages) ("w" . goblins-status-workspace)
                       ("Q" . goblins-stop-server)))
      (should (eq (goblins-test--menu-command (car binding)) (cdr binding))))
    ;; No key Evil users move or fold with.
    (dolist (key '("h" "j" "k" "l"))
      (should-not (ignore-errors (transient-get-suffix 'goblins-status-dispatch key))))))

(ert-deftest goblins-status-menu-names-what-is-at-point ()
  (goblins-test--buffer
    (setq goblins--notice "Connected"
          goblins--snapshot
          (list :sessions [(:id "o" :agent_name "rukk" :name "shell" :state "running" :cwd "/p"
                            :raid (:id "r1" :name "crew" :role nil :owner "o" :paused :false))
                           (:id "z" :agent_name "tusse" :name "shell" :state "running" :cwd "/q")]
                :raids [(:id "r1" :name "crew" :owner "o" :paused :false :members [(:id "o")])]
                :permissions []))
    (goblins--render)
    (goblins-test--goto-agent "o")
    (should (equal (substring-no-properties (goblins--menu-heading))
                   "Goblins  rukk at point · raid crew"))
    (goblins-test--goto-agent "z")
    (should (equal (substring-no-properties (goblins--menu-heading)) "Goblins  tusse at point"))
    (goto-char (point-min))
    (search-forward "Raid crew")
    (should (equal (substring-no-properties (goblins--menu-heading)) "Goblins  raid crew"))
    ;; The raid actions act on it; goblin actions need a goblin.
    (let (dissolved)
      (cl-letf (((symbol-function 'goblins-destroy-raid)
                 (lambda (_source name stop) (setq dissolved (list name stop)))))
        (goblins-status-dissolve)
        (should (equal dissolved '("crew" nil)))))
    (should-error (goblins-status-stop) :type 'user-error)
    (goto-char (point-max))
    (should (equal (substring-no-properties (goblins--menu-heading)) "Goblins  nothing at point"))
    (should-error (goblins-status-dissolve) :type 'user-error)
    ;; Goblin actions act on the goblin at point.
    (goblins-test--goto-agent "z")
    (let (stopped)
      (cl-letf (((symbol-function 'goblins-stop-goblin)
                 (lambda (_source id) (setq stopped id))))
        (goblins-status-stop)
        (should (equal stopped "z"))))))

(ert-deftest goblins-status-menu-acts-on-a-paused-raid ()
  (goblins-test--buffer
    ;; Its former owner, skarn, has since joined another raid.
    (setq goblins--notice "Connected"
          goblins--snapshot
          (list :sessions [(:id "m" :agent_name "gnask" :name "shell" :state "running" :cwd "/p"
                            :raid (:id "r1" :name "crew" :role nil :owner nil :paused t))
                           (:id "f" :agent_name "skarn" :name "shell" :state "running" :cwd "/q"
                            :raid (:id "r2" :name "other" :role nil :owner "f" :paused :false))]
                :raids [(:id "r1" :name "crew" :owner nil :paused t :members [(:id "m")])
                        (:id "r2" :name "other" :owner "f" :paused :false :members [(:id "f")])]
                :permissions [(:id "q" :session "f" :agent_name "skarn" :kind "raid-owner"
                               :package "crew" :state "pending" :approval "t"
                               :reason "the owner left the raid"
                               :preview (:raid "r1" :name "crew"
                                         :former_owner (:id "f" :agent_name "skarn")))]))
    (goblins--render)
    (goblins-test--goto "q")
    (should (equal (substring-no-properties (goblins--menu-heading)) "Goblins  raid crew"))
    (let (dissolved picked)
      (cl-letf (((symbol-function 'goblins-destroy-raid)
                 (lambda (_source name _stop) (setq dissolved name)))
                ((symbol-function 'goblins-raid-owner-pick)
                 (lambda (_source record) (push (plist-get record :id) picked))))
        (goblins-status-dissolve)
        (should (equal dissolved "crew"))
        ;; o chooses its owner from its request, its heading or its goblins.
        (goblins-choose-owner)
        (goto-char (point-min))
        (search-forward "Raid crew")
        (goblins-choose-owner)
        (goblins-test--goto-agent "m")
        (goblins-choose-owner)
        (should (equal picked '("q" "q" "q")))
        ;; A raid that is not paused has none to choose.
        (goblins-test--goto-agent "f")
        (should-error (goblins-choose-owner) :type 'user-error)))))

(ert-deftest goblins-status-menu-offers-no-launch-without-a-server ()
  (goblins-test--buffer
    (should (goblins--menu-connected-p))
    (setq goblins--subscription nil)
    (should-not (goblins--menu-connected-p))
    (dolist (key '("L" "R" "H"))
      (should (eq (plist-get (cdr (transient-get-suffix 'goblins-status-dispatch key)) :if)
                  #'goblins--menu-connected-p)))
    (should (equal (substring-no-properties (goblins--menu-heading))
                   "Goblins  server not running"))))

(ert-deftest goblins-questions-separate-decisions-and-discussion ()
  (with-temp-buffer
    (setq goblins--snapshot '(:sessions [(:id "s" :state "running")]))
    (let ((threads (list (list :id "d-c3" :session "s" :status "blocking" :unread 3)
                         (list :id "d-c2" :session "s" :status "open" :unread 1)))
          (messages (list '(:id "Keep?" :sender "s" :recipient "host" :body "Keep?"
                            :question (:context "Old users" :options ["Keep"]))
                          '(:id "answer" :sender "s" :recipient "host" :body "Answer: literal text")
                          '(:id "discussion" :sender "host" :body "Discuss: Why?")
                          '(:id "topic" :sender "s" :recipient "host" :body "Old topic"))))
      (goblins--questions-apply threads "d-c3" messages)
      (let* ((source (current-buffer)) (rows (goblins--questions-for source))
             (q (car rows)) (badge (goblins--sidebar-question-badge rows)) sent)
        (should (equal badge "?2"))
        (should (eq (get-text-property 0 'face badge) 'error))
        (should (equal (plist-get q :id) "d-c3"))
        (with-temp-buffer
          (goblins-question-mode)
          (setq goblins--question q goblins--view-source source)
          (goblins--question-render)
          (should-not (string-match-p "Other" (buffer-string)))
          (should (string-match-p "Old users" (buffer-string)))
          (goto-char (point-min))
          (search-forward "• Keep")
          (call-interactively (key-binding (kbd "RET")))
          (insert " it")
          (cl-letf (((symbol-function 'jsonrpc-request)
                     (lambda (_ method params &rest _)
                       (should (eq method 'messages.send))
                       (setq sent params))))
            (goblins-question-send))
          (should (equal (plist-get sent :body) "Keep it"))
          (should (equal (plist-get sent :in_reply_to) "Keep?"))
          (should (equal (plist-get sent :kind) "host"))
          (should (equal (plist-get sent :to) "s"))
          (should (equal (plist-get sent :conversation) "d-c3")))
        (should (equal (plist-get q :status) "blocking"))
        (should (length= (goblins--questions-for source) 2))
        (dolist (thread threads) (setf (plist-get thread :unread) 0))
        (goblins--questions-apply threads nil nil)
        (let ((goblins--snapshot '(:sessions [(:id "s" :state "stopped")])))
          (should-not (goblins--questions-for source))
          (should (memq q (goblins--questions-for source nil t))))
        (setf (plist-get (nth 0 threads) :status) "resolved")
        (goblins--questions-apply threads nil nil)
        (should (length= (goblins--questions-for source) 1))
        (goblins--questions-apply threads "d-c2" (list '(:id "reply" :body "Answer: Later" :sender "host")))
        (should (length= (goblins--questions-for source) 1))
        (setf (plist-get (nth 1 threads) :status) "resolved")
        (goblins--questions-apply threads nil nil)
        (should-not (goblins--questions-for source))
        (should (length= (goblins--questions-for source nil t) 2))))))

(ert-deftest goblins-inbox-keeps-resolved-threads-until-last-incoming-read ()
  (with-temp-buffer
    (setq goblins--snapshot '(:sessions [(:id "s" :state "running")]))
    (let ((source (current-buffer))
          (thread (list :id "c" :session "s" :unread 2 :status "resolved")))
      (goblins--questions-apply (list thread) nil nil)
      (should (equal (plist-get (car (goblins--questions-for source)) :status) "resolved"))
      (should-not (goblins--questions-for source nil t))
      (setf (plist-get thread :unread) 1)
      (goblins--questions-apply (list thread) nil nil)
      (let ((goblins--snapshot '(:sessions [(:id "s" :state "stopped")])))
        (should (length= (goblins--questions-for source) 1)))
      (setf (plist-get thread :unread) 0)
      (goblins--questions-apply (list thread) nil nil)
      (should-not (goblins--questions-for source))
      (should (length= (goblins--questions-for source nil t) 1)))))

(ert-deftest goblins-chat-markdown-is-local-to-each-message ()
  (with-temp-buffer
    (goblins-question-mode)
    (let ((called nil))
      (cl-letf (((symbol-function 'untrusted-mode) (lambda () (setq called t))))
        (setq goblins--question
              (list :name "Scout" :messages
                    (list '(:sender "s" :body "**Ready**"
                            :question (:context "```python\ndef greet():\n    return 1\n```"
                                       :recommendation "Use `greet`"))
                          '(:sender "host" :body "~~~rust\nfn hello() {}\n~~~")
                          '(:sender "s" :body "```untrusted\ntext\n```\n\n```"))))
        (goblins--question-render t)
        (should-not called)))
    (goto-char (point-min))
    (cl-flet ((has-face (word face)
                (search-forward word)
                (memq face (ensure-list (get-text-property (1- (point)) 'face)))))
      (should (has-face "fn" 'font-lock-keyword-face))
      (should (has-face "Ready" 'markdown-bold-face))
      (should (invisible-p (point)))
      (call-interactively (key-binding "u"))
      (should-not (invisible-p (point)))
      (call-interactively (key-binding "u"))
      (should (invisible-p (point)))
      (should (has-face "def" 'font-lock-keyword-face))
      (should (has-face "greet" 'font-lock-function-name-face))
      (should (has-face "Use `greet" 'markdown-inline-code-face)))))

(ert-deftest goblins-chat-aligns-visible-table-columns-without-changing-source ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (goblins-question-mode)
      (let ((inhibit-read-only t)
            (body "| Who | Status |\n| --- | ---: |\n| **Hello** | `done` |\n| 界 | a\\|b |\n| x | here |"))
        (dolist (mode (append '(markdown-mode markdown-ts-mode)
                              (when (locate-library "markdown-modern") '(markdown-modern-mode))))
          (erase-buffer)
          (insert (goblins--chat-markdown body mode))
          (should (equal (buffer-string) body))
          (cl-labels ((columns ()
                        (goto-char (point-min))
                        (cl-loop repeat 5 collect
                                 (let ((start (point)))
                                   (search-forward "|" (line-end-position))
                                   (search-forward "|" (line-end-position))
                                   (prog1 (list (car (window-text-pixel-size nil start (point)))
                                                (car (window-text-pixel-size nil start (line-end-position))))
                                     (forward-line 1))))))
            (should (length= (delete-dups (columns)) 1))
            (goblins-question-toggle-markup)
            (should (> (length (delete-dups (columns))) 1))
            (goblins-question-toggle-markup))
          (let ((code (goblins--chat-markdown (concat "```text\n" body "\n```") mode)))
            (should-not (text-property-not-all 0 (length code) 'display nil code))))))))

(ert-deftest goblins-chat-table-padding-stays-out-of-copied-text ()
  (let ((kill-ring nil)
        (interprogram-cut-function nil)
        (body "| Who | Status |\n| --- | --- |\n| **Hello** | done |"))
    (with-temp-buffer
      (goblins-question-mode)
      (let ((inhibit-read-only t))
        (insert (goblins--chat-markdown body 'markdown-mode)))
      (should (text-property-not-all (point-min) (point-max) 'display nil))
      (dotimes (i 2)
        (when (= i 1) (goblins-question-compose))
        (kill-ring-save (point-min) (1+ (length body)))
        (let ((copy (current-kill 0)))
          (should (equal copy body))
          (should-not (text-property-not-all 0 (length copy) 'display nil copy)))))))

(ert-deftest goblins-chat-tree-sitter-highlights-only-known-fences ()
  (with-temp-buffer
    (let ((goblins-chat-markdown-mode 'markdown-ts-mode)
          (called nil))
      (cl-letf (((symbol-function 'untrusted-mode) (lambda () (setq called t))))
        (insert (goblins--chat-text
                 "```untrusted\ntext\n```\n\n```python\ndef greet():\n    return 1\n```"))
        (should-not called)
        (goto-char (point-min))
        (search-forward "def")
        (should (memq 'font-lock-keyword-face (ensure-list (get-text-property (- (point) 3) 'face))))
        (should-not (memq 'font-lock-keyword-face (ensure-list (get-text-property (point) 'face))))))))

(ert-deftest goblins-chat-actions-leave-navigation-alone ()
  (with-temp-buffer
    (goblins-question-mode)
    (dolist (key '("m" "l" "1" "9" "C-SPC" "M-w" "C-s" "C-v"))
      (should (eq (lookup-key goblins-question-mode-map (kbd key))
                  (lookup-key special-mode-map (kbd key)))))
    (should (eq (key-binding (kbd "RET")) #'goblins-question-reply-here))
    (should (eq (key-binding "r") #'goblins-question-compose))
    (should (eq (key-binding "s") #'goblins-question-set-status))
    (should (eq (key-binding "i") #'goblins-question-inbox))
    (should (eq (key-binding "q") #'quit-window))))

(ert-deftest goblins-chat-evil-motions-and-actions-coexist ()
  (skip-unless (require 'evil nil t))
  (with-temp-buffer
    (goblins-question-mode)
    (evil-local-mode 1)
    (unwind-protect
        (progn
          (should (eq evil-state 'motion))
          (dolist (key '("j" "k" "l" "gg" "gm" "g0" "1" "v" "V" "y" "'"))
            (let ((motion (lookup-key evil-motion-state-map key)))
              (should motion)
              (should (eq (key-binding key) motion))))
          (should (eq (key-binding "m") #'evil-set-marker))
          (should (eq (key-binding (kbd "RET")) #'goblins-question-reply-here))
          (should (eq (key-binding "r") #'goblins-question-compose))
          (should (eq (key-binding "i") #'goblins-question-compose))
          (should (eq (key-binding "gj") #'goblins-question-next))
          (should (eq (key-binding "gk") #'goblins-question-previous))
          (should (eq (key-binding "gi") #'goblins-question-inbox))
          (should (eq (key-binding (kbd "C-c s")) #'goblins-question-set-status))
          (should-not (eq (key-binding "gs") #'goblins-question-set-status))
          (should-not (eq (key-binding "s") #'goblins-question-set-status)))
      (evil-local-mode -1))))

(ert-deftest goblins-chat-reply-at-point-and-reply-to-latest ()
  (with-temp-buffer
    (goblins-question-mode)
    (setq goblins--question
          '(:name "Scout" :messages
            ((:id "new" :body "Follow-up")
             (:id "old" :body "Which?" :question (:context "Pick one" :options ["A" "B"])))))
    (goblins--question-render t)
    (call-interactively (key-binding (kbd "M-p")))
    (should (bobp))
    (call-interactively (key-binding (kbd "M-n")))
    (should (looking-at "Scout"))
    (search-forward "Follow-up")
    (call-interactively (key-binding (kbd "M-p")))
    (search-forward "Pick one")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal goblins--question-parent "old"))
    (should (= goblins--question-start (point-max)))
    (goblins-question-cancel)
    (goto-char (point-min))
    (search-forward "• B")
    (call-interactively (key-binding (kbd "RET")))
    (should (equal goblins--question-parent "old"))
    (should (equal (buffer-substring-no-properties goblins--question-start (point-max)) "B"))
    (goblins-question-cancel)
    (goto-char (point-min))
    (call-interactively (key-binding "r"))
    (should (equal goblins--question-parent "new"))))

(ert-deftest goblins-chat-refresh-keeps-selection-and-copy ()
  (with-temp-buffer
    (goblins-question-mode)
    (let ((kill-ring nil) (transient-mark-mode t))
      (goblins--questions-apply '((:id "c" :session "s")) "c"
                               (list '(:id "old" :sender "s" :body "Copy these words")))
      (setq goblins--question (car goblins--questions))
      (goblins--question-render t)
      (goto-char (point-min))
      (search-forward "Copy ")
      (set-mark (point))
      (search-forward "words")
      (let ((bookmark (point-marker)))
        (goblins--questions-apply '((:id "c" :session "s")) "c"
                                 (list '(:id "new" :body "Incoming")
                                       '(:id "old" :body "Copy these words" :read_at 123)))
        (goblins--question-render)
        (should (string-match-p "Read" (buffer-string)))
        (should (use-region-p))
        (should (= bookmark (point)))
        (call-interactively (key-binding (kbd "M-w")))
        (should (equal (current-kill 0) "these words"))))))

(ert-deftest goblins-chat-read-requests-wait-for-the-journal-and-retry-on-failure ()
  (with-temp-buffer
    (let* ((goblins--connection 'test)
           (goblins--view-source (current-buffer))
           (goblins--questions nil)
           messages m requests)
      (goblins--questions-apply '((:id "c" :session "s")) "c"
                               (list (list :id "one" :recipient "host" :body "Hello")))
      (setq messages (plist-get (car goblins--questions) :messages)
            m (car messages))
      (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                ((symbol-function 'jsonrpc-async-request)
                 (lambda (_ _method _params &rest callbacks) (push callbacks requests))))
        (goblins--question-mark-read messages)
        (goblins--question-mark-read messages)
        (should (length= requests 1))
        (funcall (plist-get (car requests) :error-fn) nil)
        (goblins--question-mark-read messages)
        (should (length= requests 2))
        (funcall (plist-get (car requests) :timeout-fn))
        (goblins--question-mark-read messages)
        (should (length= requests 2))
        (goblins--question-mark-read messages t)
        (should (length= requests 3))
        (funcall (plist-get (car requests) :success-fn) '(:read_at 23))
        (goblins--question-mark-read messages)
        (should (length= requests 3))
        (goblins--questions-apply '((:id "c" :session "s")) "c"
                                 (list '(:id "one" :recipient "host" :read_at 23)))
        (should (equal (plist-get m :read_at) 23))
        (goblins--question-mark-read messages)
        (should (length= requests 3))))))

(ert-deftest goblins-chat-read-receipts-follow-the-selected-reader ()
  (save-window-excursion
    (with-temp-buffer
      (let ((source (current-buffer)) reads)
        (setq goblins--connection 'test)
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (goblins-question-mode)
          (setq goblins--view-source source goblins--question (list :messages nil))
          (cl-letf ((goblins--rpc-lanes (make-hash-table :test #'eq))
                    ((symbol-function 'jsonrpc-async-request)
                     (lambda (_ method params &rest callbacks)
                       (should (eq method 'messages.read))
                       (push (plist-get params :message) reads)
                       (funcall (plist-get callbacks :success-fn) nil))))
            (cl-flet ((receive (id)
                        (push (list :id id :recipient "host" :body id)
                              (plist-get goblins--question :messages))
                        (goblins--question-render)))
              (receive "live")
              (goblins--question-render)
              (let ((reader (current-buffer)))
                (with-selected-window (split-window-below)
                  (switch-to-buffer source)
                  (with-current-buffer reader (receive "background"))))
              (goto-char (point-min))
              (receive "scrolled")
              (goto-char (point-max))
              (receive "following")
              (should (equal reads '("following" "live"))))))))))

(ert-deftest goblins-chat-ending-a-draft-preserves-marks-and-appends-once ()
  (with-temp-buffer
    (goblins-question-mode)
    (setq goblins--question (list :messages (list (list :id "one" :body "First message"))))
    (goblins--question-render t)
    (search-backward "message")
    (set-mark (point))
    (let ((pos (point)) (bookmark (point-marker)))
      (goblins-question-compose)
      (insert "Draft\nmore")
      (push '(:id "two" :body "Follow-up") (plist-get goblins--question :messages))
      (goblins-question-cancel)
      (should (= (mark t) pos))
      (should (= bookmark pos))
      (should (eobp))
      (should-not (string-match-p "Draft\\|❯" (buffer-string)))
      (should (= 1 (how-many "First message" (point-min) (point-max))))
      (should (= 1 (how-many "Follow-up" (point-min) (point-max)))))))

(ert-deftest goblins-chat-follows-only-at-end ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (goblins-question-mode)
      (setq goblins--question
            (list :name "Scout" :messages
                  (list '(:id "last" :sender "host" :body "Last")
                        (list :id "first" :sender "s" :body
                              (mapconcat #'number-to-string (number-sequence 1 120) "\n")))))
      (goblins--question-render t)
      (should (eobp))
      (should (< (string-match "Scout" (buffer-string)) (string-match "Last" (buffer-string))))
      (goto-char (point-min))
      (forward-line 35)
      (set-window-start nil (point))
      (forward-line 3)
      (let ((top (window-start)) (pos (point)))
        (push '(:id "third" :sender "s" :body "Third") (plist-get goblins--question :messages))
        (goblins--question-render)
        (should (= (point) pos))
        (should (= (window-start) top)))
      (let ((reader (selected-window)) (chat (current-buffer))
            (top (window-start)) (pos (point)))
        (with-selected-window (split-window-below)
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (with-current-buffer chat
            (goblins--question-render)
            (should (= (window-point reader) pos))
            (should (= (window-start reader) top))
            (set-window-point reader (point-max))
            (push '(:id "incoming" :body "While editing") (plist-get goblins--question :messages))
            (goblins--question-render)
            (should (= (window-point reader) (point-max))))))
      (should (eobp))
      (push '(:id "fourth" :sender "host" :body "Fourth") (plist-get goblins--question :messages))
      (goblins--question-render)
      (should (eobp))
      (should (string-match-p "Fourth" (buffer-string)))
      (should (string-match-p "Third" (buffer-string)))
      (should (string-match-p "Fourth" (buffer-string)))
      (call-interactively (key-binding "r"))
      (should (eq (key-binding (kbd "RET")) #'goblins-question-send))
      (insert "Hi")
      (call-interactively (key-binding (kbd "C-j")))
      (insert "again")
      (should (equal (buffer-substring-no-properties goblins--question-start (point-max))
                     "Hi\nagain"))
      (dolist (key '("S-<return>" "S-RET"))
        (call-interactively (key-binding (kbd key))))
      (should (equal (buffer-substring-no-properties goblins--question-start (point-max))
                     "Hi\nagain\n\n")))))

(ert-deftest goblins-chat-formatter-customization-accepts-plain-text-and-lazy-modes ()
  (require 'wid-edit)
  (let ((field (widget-convert (get 'goblins-chat-markdown-mode 'custom-type))))
    (dolist (value (list nil 'goblins-test-unloaded-mode #'text-mode (lambda () nil)))
      (should (widget-apply field :match value)))
    (should-not (widget-apply field :match 42))))

(ert-deftest goblins-chat-formatter-is-swappable-without-changing-the-reader ()
  (with-temp-buffer
    (goblins-question-mode)
    (let ((goblins-chat-markdown-mode
           (lambda ()
             (let ((ov (make-overlay 1 2)))
               (overlay-put ov 'face 'bold)
               (overlay-put ov 'display "")
               (overlay-put ov 'keymap (make-sparse-keymap)))
             (overlay-put (make-overlay 2 5) 'face 'bold)
             (overlay-put (make-overlay 2 6) 'face 'italic)
             (put-text-property 2 5 'face 'underline))))
      (let ((styled (goblins--chat-text "*yes*")))
        (should (eq (get-text-property 0 'face styled) 'bold))
        (should (equal (get-text-property 1 'face styled) '(bold italic underline)))
        (should (get-text-property 0 'invisible styled))
        (should-not (get-text-property 0 'keymap styled))
        (should-not (get-text-property 0 'display styled)))
      (setq goblins-chat-markdown-mode nil)
      (should (equal-including-properties (goblins--chat-text "*yes*") "*yes*"))
      (should (eq major-mode 'goblins-question-mode)))))

(ert-deftest goblins-inbox-and-conversation-use-normal-display-rules ()
  (save-window-excursion
    (let* ((source (current-buffer))
           (goblins--questions-list " *normal inbox*")
           (goblins--question-reader " *normal reader*")
           (display-buffer-alist '(("normal reader" display-buffer-same-window)))
           (original (selected-window)))
      (unwind-protect
          (progn
            (goblins--questions-show source)
            (should-not (window-parameter nil 'window-side))
            (goblins--question-open source '(:name "Scout" :messages ((:body "Hello"))))
            (should (eq (selected-window) original))
            (should (equal (buffer-name) goblins--question-reader))
            (should-not (window-parameter nil 'window-side)))
        (dolist (name (list goblins--questions-list goblins--question-reader))
          (when (get-buffer name) (kill-buffer name)))))))

(ert-deftest goblins-question-side-window-preserves-editor-and-draft ()
  (save-window-excursion
    (let ((source (generate-new-buffer " *question status*"))
          (goblins--questions-list " *question list*")
          (goblins--question-reader " *question reader*")
          (display-buffer-alist '(("question reader" display-buffer-in-side-window
                                   (side . right) (window-width . 52))))
          (main (selected-window)) (original (window-buffer)))
      (unwind-protect
          (progn
            (with-current-buffer source
              (setq goblins--snapshot '(:sessions [(:id "s" :state "running")])
                    goblins--questions
                    (list (list :sender "s" :name "Scout" :subject "Keep it?"
                                :created 1000 :messages '((:id "original" :body "Keep it?"))))))
            (goblins--questions-show source)
            (should (string-match-p "Keep it" (buffer-string)))
            (with-current-buffer source
              (setq goblins--snapshot '(:sessions []))
              (goblins--views-after-snapshot))
            (should-not (string-match-p "Keep it" (buffer-string)))
            (with-current-buffer source
              (setq goblins--snapshot '(:sessions [(:id "s" :state "running")]))
              (goblins--views-after-snapshot))
            (call-interactively (key-binding (kbd "RET")))
            (should (eq (window-parameter nil 'window-side) 'right))
            (should-not (get-buffer-window goblins--questions-list))
            (should (derived-mode-p 'goblins-question-mode))
            (let ((last-command-event ?r)) (call-interactively (key-binding "r")))
            (insert "Why?")
            (with-current-buffer source
              (push '(:sender "s" :id "new" :body "New context")
                    (plist-get (car goblins--questions) :messages))
              (goblins--questions-changed))
            (should (equal goblins--question-parent "original"))
            (should (equal (buffer-substring goblins--question-start (point-max)) "Why?"))
            (call-interactively (key-binding (kbd "C-c C-k")))
            (should (string-match-p "New context" (buffer-string)))
            (call-interactively (key-binding "q"))
            (should (eq main (selected-window)))
            (should (eq original (current-buffer))))
        (dolist (buffer (list source goblins--questions-list goblins--question-reader))
          (when (get-buffer buffer) (kill-buffer buffer)))))))

(ert-deftest goblins-send-message-does-not-visit-agent ()
  (let ((original (current-buffer)) (window (selected-window)) sent)
    (cl-letf (((symbol-function 'goblins--host-call)
               (lambda (source method params)
                 (should (eq source original))
                 (should (eq method 'messages.send))
                 (setq sent params)
                 '(:recipient_name "host"))))
      (goblins-send-message original "session-42" "How is it going?")
      (should (equal (plist-get sent :to) "session-42"))
      (should (equal (plist-get sent :kind) "host"))
      (should (equal (plist-get sent :type) "text"))
      (should (equal (plist-get sent :body) "How is it going?"))
      (should (eq window (selected-window)))
      (should (eq original (current-buffer))))))

(defmacro goblins-test--first-draft (answer &rest body)
  "Run BODY in a first draft to goblin s, opened from the sidebar.
ANSWER, a function of the parameters, answers `messages.send'; `sent' holds
those parameters, newest first, and `source' the status buffer."
  (declare (indent 1))
  `(save-window-excursion
     (let ((source (generate-new-buffer " *direct status*"))
           (goblins--questions-list " *direct inbox*")
           (goblins--question-reader " *direct reader*")
           (goblins--rpc-lanes (make-hash-table :test #'eq))
           sent)
       (unwind-protect
           (cl-letf (((symbol-function 'jsonrpc-request)
                      (lambda (_ method params &rest _)
                        (should (eq method 'messages.send))
                        (push params sent)
                        (funcall ,answer params))))
             (with-current-buffer source
               (setq goblins--connection 'connection
                     goblins--snapshot '(:sessions [(:id "s" :agent_name "scout" :state "running")])))
             (with-temp-buffer
               (goblins-sidebar-mode)
               (setq goblins--sidebar-source source)
               (let ((inhibit-read-only t)) (insert (propertize "scout\n" 'goblins-id "s")))
               (goto-char (point-min))
               (cl-letf (((symbol-function 'goblins--sidebar-ensure-source) (lambda () source)))
                 (call-interactively (lookup-key goblins-sidebar-mode-map "s"))))
             (switch-to-buffer goblins--question-reader)
             ,@body)
         (dolist (buffer (list source goblins--questions-list goblins--question-reader))
           (when (get-buffer buffer) (kill-buffer buffer)))))))

(defun goblins-test--sent (params)
  "The daemon's answer to PARAMS of `messages.send'."
  (list :id "m1" :conversation (or (plist-get params :conversation) "c1") :sender "host"
        :recipient "s" :body (plist-get params :body) :created_at 1000 :read_at nil
        :delivery (plist-get params :delivery)))

(ert-deftest goblins-first-message-is-a-local-draft-until-it-is-sent ()
  (goblins-test--first-draft #'goblins-test--sent
    (should (derived-mode-p 'goblins-question-draft-mode))
    (insert "never mind")
    (call-interactively (key-binding (kbd "C-c C-k")))
    (should-not sent)
    (should-not (get-buffer goblins--question-reader))
    (should-not (buffer-local-value 'goblins--questions source)))
  (goblins-test--first-draft #'goblins-test--sent
    (should-error (call-interactively (key-binding (kbd "RET"))) :type 'user-error)
    (insert "hello")
    (call-interactively (key-binding (kbd "RET")))
    ;; An ordinary send starts the conversation the reader now shows.
    (should (equal (plist-get (car sent) :to) "s"))
    (should-not (plist-member (car sent) :conversation))
    (should-not (plist-member (car sent) :in_reply_to))
    (should-not (plist-member (car sent) :delivery))
    (should (derived-mode-p 'goblins-question-mode))
    (should (equal (plist-get goblins--question :id) "c1"))
    (should (memq goblins--question (buffer-local-value 'goblins--questions source)))
    (should (string-match-p "hello" (buffer-string)))
    (should-not (string-match-p "Direct" (buffer-string)))))

(ert-deftest goblins-a-new-conversation-goes-on-once-the-daemon-lists-it ()
  ;; A refresh under way at the first send does not know the conversation yet.
  (dolist (stale '(nil t))
    (goblins-test--first-draft #'goblins-test--sent
      (insert "hello")
      (call-interactively (key-binding (kbd "RET")))
      (with-current-buffer source
        (when stale (goblins--questions-apply nil "c1" nil))
        (goblins--questions-apply
         '((:id "c1" :session "s" :status "open" :subject "hello" :created_at 1000 :unread 1))
         "c1" (list (list :id "m2" :sender "s" :recipient "host" :body "hi there" :created_at 1001)
                    (list :id "m1" :sender "host" :recipient "s" :body "hello" :created_at 1000))))
      (dolist (text '("hello" "hi there"))
        (should (= 1 (how-many text (point-min) (point-max)))))
      (goblins-question-compose)
      (insert "and more")
      (call-interactively (key-binding (kbd "RET")))
      (should (equal (plist-get (car sent) :body) "and more"))
      (should (equal (plist-get (car sent) :conversation) "c1"))
      (should (equal (plist-get (car sent) :in_reply_to) "m2")))))

(ert-deftest goblins-direct-send-is-chosen-per-message-and-shown ()
  (goblins-test--first-draft #'goblins-test--sent
    (should-not (where-is-internal #'goblins-question-send-direct goblins-question-draft-mode-map))
    (dolist (key '("RET" "C-c C-c"))
      (should (eq (key-binding (kbd key)) #'goblins-question-send)))
    (insert "/review\n  now")
    (call-interactively #'goblins-question-send-direct)
    (should (equal (plist-get (car sent) :body) "/review\n  now"))
    (should (equal (plist-get (car sent) :delivery) "direct"))
    (should (string-match-p "  Direct\n" (buffer-string)))
    ;; The next message in the conversation is an ordinary one again.
    (goblins-question-compose)
    (insert "thanks")
    (call-interactively (key-binding (kbd "C-c C-c")))
    (should (equal (plist-get (car sent) :conversation) "c1"))
    (should (equal (plist-get (car sent) :in_reply_to) "m1"))
    (should-not (plist-member (car sent) :delivery))))

(ert-deftest goblins-direct-send-that-fails-keeps-the-draft-and-never-retries ()
  (dolist (failure '(((jsonrpc-error-code . -32009) (jsonrpc-error-message . "a dialog is open"))
                     ((jsonrpc-error-code . -32011) (jsonrpc-error-message . "unconfirmed"))
                     ((jsonrpc-error-message . "timed out"))))
    (let ((failing t))
      (goblins-test--first-draft
          (lambda (params)
            (if failing (signal 'jsonrpc-error (cons "failed" failure))
              (goblins-test--sent params)))
        (insert "/review")
        (cl-letf (((symbol-function 'goblins--rpc-close) #'ignore))
          (let ((err (should-error (call-interactively #'goblins-question-send-direct)
                                   :type 'user-error)))
            (should (string-match-p (if (eql -32009 (alist-get 'jsonrpc-error-code failure))
                                        "Not delivered: a dialog is open"
                                      "Unconfirmed")
                                    (cadr err)))))
        (should (length= sent 1))
        (should-not (buffer-local-value 'goblins--questions source))
        ;; Still an editable draft, outside the ordinary retry of an
        ;; uncertain send: an edited text goes out under a new key.
        (should-not goblins--question-attempt)
        (insert " now")
        (setq failing nil)
        (call-interactively (key-binding (kbd "RET")))
        (should (equal (plist-get (car sent) :body) "/review now"))
        (should-not (plist-member (car sent) :delivery))
        (should-not (equal (plist-get (car sent) :key) (plist-get (cadr sent) :key)))))))

;; Secrets: a stand-in for goblins-secret, and prompts answered by real keys.
(defconst goblins-test--token "sentinel-7c2e9b")

(defmacro goblins-test--secrets (status &rest body)
  "Run BODY with a stand-in goblins-secret beside `goblins-executable'.
It has npm and goblins-github stored, prints STATUS, an object as for
`json-serialize', and fails with the text of the file \"fail\".  (runs)
returns and forgets its runs, each (DIRECTORY ARGUMENTS INPUT), and ROOT is
its directory.  Also check that no run left `goblins-test--token' in Emacs."
  (declare (indent 1))
  `(let* ((root (file-name-as-directory (file-truename (make-temp-file "goblins-secrets" t))))
          (goblins-executable (expand-file-name "goblins" root))
          (process-environment
           (cons (concat "GOBLINS_SSH="
                         (expand-file-name "../tests/fake-ssh"
                                           (file-name-directory (file-truename (locate-library "goblins")))))
                 process-environment))
          (make-process (symbol-function 'make-process))
          commands)
     (with-temp-file (expand-file-name "status" root) (insert (json-serialize ,status)))
     (with-temp-file (expand-file-name "goblins-secret" root)
       (insert "#!/bin/sh\nroot=" (shell-quote-argument root) "
if [ -e \"$root/fail\" ]; then cat \"$root/fail\" >&2; exit 1; fi
input=$(cat)
printf '%s\\n%s\\n%s\\n' \"$PWD\" \"$*\" \"$input\" >> \"$root/runs\"
case \" $* \" in
*' list '*) echo '{\"secrets\":[\"npm\",\"goblins-github\"]}' ;;
*' status '*) cat \"$root/status\" ;;
*) echo \"done: $*\" ;;
esac\n"))
     (set-file-modes (expand-file-name "goblins-secret" root) #o755)
     (unwind-protect
         (cl-letf (((symbol-function 'make-process)
                    (lambda (&rest plist)
                      (push (plist-get plist :command) commands)
                      (apply make-process plist))))
           (cl-flet ((runs ()
                       (let ((file (expand-file-name "runs" root)))
                         (when (file-exists-p file)
                           (prog1 (seq-partition
                                   (with-temp-buffer
                                     (insert-file-contents file)
                                     (butlast (split-string (buffer-string) "\n")))
                                   3)
                             (delete-file file))))))
             ,@body)
           (should-not (goblins-test--token-in-emacs commands)))
       (delete-directory root t))))

(defconst goblins-test--file load-file-name "This file, as loaded.")

(defun goblins-test--token-in-emacs (commands)
  "The places in Emacs, or COMMANDS, that still have `goblins-test--token'.
Not the buffer visiting this file, which ERT opens after a failed test."
  (cl-loop
   for (place . content) in
   (append (list (cons 'commands commands) (cons 'command-history command-history)
                 (cons 'minibuffer-history minibuffer-history) (cons 'kill-ring kill-ring))
           (mapcar (lambda (buffer)
                     (cons (buffer-name buffer)
                           (with-current-buffer buffer
                             (save-restriction (widen) (buffer-string)))))
                   (remq (and goblins-test--file (find-buffer-visiting goblins-test--file))
                         (buffer-list))))
   when (string-search goblins-test--token (format "%S" content)) collect place))

(defun goblins-test--type (command &rest answers)
  "Run COMMAND, typing each of ANSWERS and RET at its prompts.
An answer that is a character is typed alone, for `y-or-n-p'."
  (let ((completing-read-function #'completing-read-default)
        (map (make-sparse-keymap)))
    (define-key map (kbd "<f9>") command)
    ;; Keys go to the selected window's buffer.
    (save-window-excursion
      (let ((point (point)))
        (switch-to-buffer (current-buffer))
        (goto-char point))
      (let ((emulation-mode-map-alists (list (list (cons t map)))))
        (execute-kbd-macro
         (vconcat [f9] (mapcan (lambda (answer)
                                 (if (characterp answer) (list answer)
                                   (append (string-to-list answer) (list ?\r))))
                               answers)))))))

(defconst goblins-test--secret-status
  '(:goblin "snikk" :session "session-a" :grants (:NPM_TOKEN "npm")
    :project (:directory "/" :error :null
              :secrets [(:variable "API_KEY" :secret "npm" :approved t)
                        (:variable "GH_TOKEN" :secret "goblins-github" :approved :false)])))

(ert-deftest goblins-secret-add-stores-a-new-secret-for-the-project ()
  (goblins-test--secrets goblins-test--secret-status
    (let ((project-find-functions nil)
          (goblins-state-directory "/tmp/goblins-test"))
      (with-temp-buffer
        (setq default-directory root)
        (goblins-test--type #'goblins-secret-add "new" goblins-test--token "GH_TOKEN")
        (should (equal (mapcar #'cdr (runs))
                       `(("--state-dir /tmp/goblins-test list --json" "")
                         ("--state-dir /tmp/goblins-test add new --as GH_TOKEN"
                          ,goblins-test--token))))
        ;; A stored one keeps its value, so nothing asks for it.
        (goblins-test--type #'goblins-secret-add "npm" "NPM_TOKEN")
        (should (equal (cadr (runs))
                       (list (directory-file-name root)
                             "--state-dir /tmp/goblins-test add npm --as NPM_TOKEN" "")))
        ;; Nothing is stored without a value, or from inside a goblin.
        (should-error (goblins-test--type #'goblins-secret-add "new" "") :type 'user-error)
        (setq default-directory "/goblins:snikk:/p/")
        (should-error (goblins-secret-add) :type 'user-error)
        (should (equal (length (runs)) 1))))))

(ert-deftest goblins-secret-unlock-says-what-to-do-when-gpg-cannot-ask ()
  (goblins-test--secrets goblins-test--secret-status
    (let ((goblins-state-directory "/tmp/goblins-test"))
      (goblins-secret-unlock)
      (should (equal (cadar (runs)) "--state-dir /tmp/goblins-test unlock"))
      (with-temp-file (expand-file-name "fail" root)
        (insert "goblins-secret: cannot decrypt /s.gpg: gpg: decryption failed\ngpg: No pinentry\n"))
      (should (equal (error-message-string (should-error (goblins-secret-unlock) :type 'user-error))
                     (concat "cannot decrypt /s.gpg: gpg: decryption failed; gpg: No pinentry (if GPG"
                             " is locked, run goblins-secret unlock in a terminal on this machine)"))))))

(ert-deftest goblins-sidebar-gives-a-goblin-a-secret-and-takes-it-back ()
  (goblins-test--secrets goblins-test--secret-status
    (goblins-test--raid-sidebar
      ;; A secret is for one goblin, not for a raid.
      (goto-char (point-min))
      (should-error (call-interactively (key-binding (kbd "+ s"))) :type 'user-error)
      (re-search-forward "session-a")
      (should (eq (key-binding (kbd "+ s")) #'goblins-sidebar-grant-secret))
      (should (eq (key-binding (kbd "+ S")) #'goblins-sidebar-revoke-secret))
      ;; A new one for this goblin only.
      (goblins-test--type #'goblins-sidebar-grant-secret "new" goblins-test--token "NEW" ?n)
      (should (equal (mapcar #'cdr (runs))
                     `(("--state-dir /tmp/goblins-test status session-a --json" "")
                       ("--state-dir /tmp/goblins-test list --json" "")
                       ("--state-dir /tmp/goblins-test grant session-a NEW=new"
                        ,goblins-test--token))))
      ;; For the project too: its directory gets the value, once.
      (goblins-test--type #'goblins-sidebar-grant-secret "new" goblins-test--token "NEW" ?y)
      (should (equal (cddr (runs))
                     `(("/" "--state-dir /tmp/goblins-test add new --as NEW" ,goblins-test--token)
                       (,(directory-file-name (expand-file-name "~/"))
                        "--state-dir /tmp/goblins-test grant session-a NEW=new" ""))))
      ;; What .goblins asks for has its variable filled in.
      (goblins-test--type #'goblins-sidebar-grant-secret "goblins-github" "" ?n)
      (should (equal (cadr (car (last (runs))))
                     "--state-dir /tmp/goblins-test grant session-a GH_TOKEN=goblins-github"))
      (goblins-test--type #'goblins-sidebar-revoke-secret "NPM_TOKEN")
      (should (equal (cadr (car (last (runs))))
                     "--state-dir /tmp/goblins-test revoke session-a NPM_TOKEN")))))

(ert-deftest goblins-sidebar-secrets-put-unapproved-ones-first ()
  (goblins-test--secrets goblins-test--secret-status
    (let (offered)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let ((metadata (completion-metadata "" table nil)))
                     (setq offered (mapcar (completion-metadata-get metadata 'annotation-function)
                                           (all-completions "" table)))
                     (should (eq (completion-metadata-get metadata 'display-sort-function) #'identity))
                     (car (all-completions "" table))))))
        (should (equal (goblins--read-secret "/tmp/goblins-test" "Secret: "
                                             '(("goblins-github" . "GH_TOKEN")))
                       '("goblins-github")))
        (should (equal offered '("  asked for in .goblins as GH_TOKEN, not approved" nil)))))))

(ert-deftest goblins-sidebar-secrets-need-no-project-and-report-no-grants ()
  (goblins-test--secrets '(:goblin "snikk" :session "session-a" :grants #s(hash-table) :project :null)
    (goblins-test--raid-sidebar
      (re-search-forward "session-a")
      ;; No question about a project the goblin does not have.
      (goblins-test--type #'goblins-sidebar-grant-secret "npm" "NPM_TOKEN")
      (should (equal (cadr (car (last (runs))))
                     "--state-dir /tmp/goblins-test grant session-a NPM_TOKEN=npm"))
      (should (string-match-p "No secrets were granted to snikk"
                              (error-message-string
                               (should-error (goblins-sidebar-revoke-secret) :type 'user-error)))))))

(ert-deftest goblins-secrets-of-a-remote-daemon-stay-on-its-machine ()
  (goblins-test--secrets goblins-test--secret-status
    (goblins-test--daemons
      (let ((goblins-endpoints `(("buildbox" :host "buildbox" :state-dir "/run/goblins"
                                  :program ,goblins-executable)))
            (goblins-executable "/nonexistent/goblins"))
        (goto-char (point-min))
        (re-search-forward "bork")
        (goblins-test--type #'goblins-sidebar-grant-secret "new" goblins-test--token "IT'S" ?y)
        (should (equal (runs)
                       `((,(directory-file-name (expand-file-name "~/"))
                          "--state-dir /run/goblins status b-1 --json" "")
                         (,(directory-file-name (expand-file-name "~/"))
                          "--state-dir /run/goblins list --json" "")
                         ("/" "--state-dir /run/goblins add new --as IT'S" ,goblins-test--token)
                         (,(directory-file-name (expand-file-name "~/"))
                          "--state-dir /run/goblins grant b-1 IT'S=new" ""))))
        ;; Every run went through ssh, to that machine.
        (dolist (command commands)
          (should (equal (seq-subseq command 1 3) '("-T" "buildbox"))))
        ;; A project there is added there; one here is refused.
        (cl-letf (((symbol-function 'goblins--launch-directory) (lambda () default-directory)))
          (with-temp-buffer
            (setq default-directory "/ssh:buildbox:/")
            (goblins-test--type #'goblins-secret-add "npm" "NPM_TOKEN")
            (should (equal (cadr (runs))
                           '("/" "--state-dir /run/goblins add npm --as NPM_TOKEN" "")))
            (setq default-directory "/" goblins--directory "/ssh:buildbox:/run/goblins")
            (should-error (goblins-secret-add) :type 'user-error)
            (should-not (runs))
            (with-temp-file (expand-file-name "fail" root)
              (insert "goblins-secret: cannot decrypt /s.gpg: gpg: No pinentry"))
            (should (string-suffix-p "run goblins-secret unlock in a terminal on buildbox)"
                                     (error-message-string
                                      (should-error (goblins-secret-unlock) :type 'user-error))))))))))

(defun goblins-test-secrets-live ()
  "Add and grant secrets to a real goblin; see tests/test_secrets.py."
  (setq goblins-executable (getenv "GOBLINS_TEST_SECRETS"))
  (let* ((state (getenv "GOBLINS_TEST_STATE"))
         (id (getenv "GOBLINS_TEST_AGENT"))
         (remote (getenv "GOBLINS_TEST_REMOTE"))
         (goblins-endpoints (and remote `(("box" :host "box" :state-dir ,state
                                           :program ,goblins-executable))))
         (key (if remote (goblins--endpoint-key (car goblins-endpoints)) state)))
    (goblins-test--sidebar (list (goblins-test--session id :cwd "/p"))
      (with-current-buffer source (setq goblins--directory key))
      (setq goblins--directory key)
      (goblins--sidebar-render)
      (goto-char (point-min))
      (goto-char (text-property-any (point-min) (point-max) 'goblins-id id))
      (goblins-secret-unlock)
      (goblins-test--type #'goblins-sidebar-grant-secret
                          "emacs" goblins-test--token "FROM_EMACS" ?y)
      (goblins-test--type #'goblins-sidebar-grant-secret "emacs" "ONLY_HERE" ?n)
      (goblins-test--type #'goblins-sidebar-grant-secret "emacs" "TAKEN_BACK" ?n)
      (goblins-test--type #'goblins-sidebar-revoke-secret "TAKEN_BACK"))
    (when-let* ((found (goblins-test--token-in-emacs nil)))
      (error "The value is still in %s" found))
    (kill-emacs 0)))
