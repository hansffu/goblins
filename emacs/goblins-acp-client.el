;;; goblins-acp-client.el --- Asynchronous Goblins viewer connection -*- lexical-binding: t; -*-

;; Each attachment owns a relay process.  Only the relay uses the agent's ACP protocol.
;; This side speaks the line-oriented viewer protocol in docs/VIEWER.org.

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'goblins-acp-client-generated)

(cl-defstruct (goblins-acp-client (:constructor goblins-acp-client--create))
  process input stderr snapshot (phase 'starting) (serial 0)
  (pending (make-hash-table :test #'eql)) on-ready on-events on-close)

(defun goblins-acp-client--param (key value type &optional optional)
  "Encode one named argument, omitting absent optional arguments."
  (unless (and optional (null value))
    (unless (pcase type
              ('string (stringp value))
              ('integer (and (integerp value) (<= 0 value #xffffffffffffffff)))
              ('boolean (memq value '(t :false)))
              ('object (or (hash-table-p value) (and (consp value) (keywordp (car value))))))
      (error "Expected %s for %s" type key))
    (list key value)))

(defun goblins-acp-client--request (client method reader success failure &rest arguments)
  (unless (or (eq (goblins-acp-client-phase client) 'attached)
              (and (eq (goblins-acp-client-phase client) 'ready) (equal method "attach")))
    (user-error "Viewer cannot send %s while %s" method (goblins-acp-client-phase client)))
  (let* ((id (cl-incf (goblins-acp-client-serial client)))
         (pending (goblins-acp-client-pending client))
         (frame (concat (json-serialize
                         (list :jsonrpc "2.0" :id id :method method
                               :params (or (apply #'append arguments) (make-hash-table))))
                        "\n")))
    (when (> (string-bytes frame) (* 1024 1024))
      (user-error "Viewer request exceeds 1 MiB"))
    (puthash id (list method reader success failure) pending)
    (condition-case err
        (process-send-string (goblins-acp-client-process client) frame)
      (error
       (remhash id pending)
       (goblins-acp-client--finish client (error-message-string err))
       (signal (car err) (cdr err))))
    id))

(defun goblins-acp-client--fail (callback err)
  (if callback (funcall callback err)
    (message "Goblins viewer: %s" (plist-get err :message))))

(defun goblins-acp-client--finish (client reason)
  (unless (eq (goblins-acp-client-phase client) 'closed)
    (setf (goblins-acp-client-phase client) 'closed)
    (when-let* ((process (goblins-acp-client-process client)))
      (delete-process process))
    (dolist (buffer (list (goblins-acp-client-input client) (goblins-acp-client-stderr client)))
      (when (buffer-live-p buffer) (kill-buffer buffer)))
    (let ((pending (goblins-acp-client-pending client))
          (err (list :message (or reason "Viewer closed") :disconnected t)))
      (maphash (lambda (_id entry)
                 (with-demoted-errors "Viewer failure callback: %S"
                   (goblins-acp-client--fail (nth 3 entry) err)))
               pending)
      (clrhash pending))
    (when-let* ((callback (goblins-acp-client-on-close client)))
      (funcall callback reason))))

(defun goblins-acp-client-close (client)
  "Close CLIENT without retrying outstanding requests."
  (goblins-acp-client--finish client nil))

(defun goblins-acp-client--response (client frame)
  (let* ((id (plist-get frame :id))
         (pending (goblins-acp-client-pending client))
         (entry (gethash id pending)))
    (unless entry (error "Unexpected viewer response ID %S" id))
    (pcase-let ((`(,method ,reader ,success ,failure) entry))
      (if-let* ((err (plist-get frame :error)))
          (progn
            (remhash id pending)
            (goblins-acp-client--fail failure err))
        ;; Leave the call pending if validation fails so shutdown fails it too.
        (let ((result (funcall reader (plist-get frame :result))))
          (remhash id pending)
          (when (equal method "attach")
            (setf (goblins-acp-client-phase client) 'attached))
          (when success (funcall success result)))))))

(defun goblins-acp-client--receive (client frame)
  (unless (equal (plist-get frame :jsonrpc) "2.0") (error "Invalid viewer frame"))
  (let ((method (plist-get frame :method)))
    (if (null method)
        (goblins-acp-client--response client frame)
      (when-let* ((reader (cdr (assoc method goblins-acp-client-notification-readers)))
                  (params (funcall reader (plist-get frame :params))))
        (pcase method
          ("ready"
           (unless (and (eq (goblins-acp-client-phase client) 'starting)
                        (equal (plist-get params :version) 1))
             (error "Unsupported or repeated viewer handshake"))
           (setf (goblins-acp-client-phase client) 'ready)
           (funcall (goblins-acp-client-on-ready client) client))
          ("events"
           (when-let* ((callback (goblins-acp-client-on-events client)))
             (funcall callback params)))
          ("disconnected"
           (goblins-acp-client--finish client (plist-get params :reason))))))))

(defun goblins-acp-client--filter (client bytes)
  ;; Accumulate raw bytes through LF, including split UTF-8 characters.
  ;; Consume each frame before invoking callbacks, which may close CLIENT.
  (let ((input (goblins-acp-client-input client)))
    (with-current-buffer input
      ;; Keep point at the first unscanned byte of a partial frame.
      (save-excursion
        (goto-char (point-max))
        (insert bytes)))
    ;; An onAttach client has no terminal screen.  Its bridge sends a
    ;; zero length, possibly split across reads or joined to ready.
    (when (goblins-acp-client-snapshot client)
      (with-current-buffer input
        (when (>= (buffer-size) 4)
          (unless (equal (delete-and-extract-region 1 5) (unibyte-string 0 0 0 0))
            (error "Expected an empty viewer terminal snapshot"))
          (setf (goblins-acp-client-snapshot client) nil))))
    (while-let ((line (and (buffer-live-p input)
                           (not (goblins-acp-client-snapshot client))
                           (with-current-buffer input
                             (when (search-forward "\n" nil 'move)
                               (delete-and-extract-region (point-min) (point)))))))
      (goblins-acp-client--receive
       client (json-parse-string (decode-coding-string line 'utf-8-unix)
                                 :object-type 'plist :null-object nil :false-object :false)))))

(defun goblins-acp-client--sentinel (client process event)
  (unless (or (process-live-p process) (eq (goblins-acp-client-phase client) 'closed))
    (goblins-acp-client--finish
     client
     (cond ((with-current-buffer (goblins-acp-client-input client) (> (buffer-size) 0))
            "Truncated viewer frame")
           ((or (eq (goblins-acp-client-phase client) 'starting)
                (not (eq (process-status process) 'exit))
                (not (zerop (process-exit-status process))))
            (with-current-buffer (goblins-acp-client-stderr client)
              (string-trim (concat event (buffer-string)))))))))

(cl-defun goblins-acp-client-open (command &key snapshot on-ready on-events on-close)
  "Start the viewer relay COMMAND and return a standalone client.
With SNAPSHOT, append the CLI snapshot options and use pipes so SSH
keeps remote diagnostics separate from viewer frames.
ON-READY receives the client after handshake and should call
`goblins-acp-client-attach'.  ON-EVENTS receives each Events plist in
wire order.  ON-CLOSE receives a diagnostic or nil for a clean close.
Request callbacks receive a result or error plist.  On connection loss,
pending errors include :disconnected t and the outcome is unknown."
  (unless (functionp on-ready) (error "Missing viewer ready callback"))
  (let* ((process-environment (cons "GOBLINS_NEW_TERMINAL=1" process-environment))
         (input (generate-new-buffer " *Goblins viewer input*"))
         (stderr (generate-new-buffer " *Goblins viewer stderr*"))
         (client (goblins-acp-client--create :input input :stderr stderr :snapshot snapshot
                                             :on-ready on-ready :on-events on-events
                                             :on-close on-close)))
    (with-current-buffer input (set-buffer-multibyte nil))
    (condition-case err
        (progn
          (setf (goblins-acp-client-process client)
                (make-process
                 :name "goblins-viewer"
                 :command (if snapshot (append command '("--snapshot" "--size" "24x80")) command)
                 :connection-type (if snapshot 'pipe 'pty)
                 :coding '(binary . utf-8-unix) :noquery t :stderr stderr
                 :filter (lambda (_process bytes)
                           (condition-case problem
                               (goblins-acp-client--filter client bytes)
                             (error (goblins-acp-client--finish client (error-message-string problem)))))
                 :sentinel (lambda (process event)
                             (goblins-acp-client--sentinel client process event))))
          (set-process-sentinel (get-buffer-process stderr) #'ignore)
          client)
      (error
       (goblins-acp-client--finish client (error-message-string err))
       (signal (car err) (cdr err))))))

(provide 'goblins-acp-client)
;;; goblins-acp-client.el ends here
