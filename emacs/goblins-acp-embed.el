;;; goblins-acp-embed.el --- HTML pages in agent chats -*- lexical-binding: t; no-byte-compile: t; -*-

;; The goblin serves each page, and its trusted wrapper talks to this file.
;; Emacs hears from a wrapper through changes of its address fragment, which
;; carry a key that the page inside cannot know, and answers with scripts.
;; Each page has one browser widget that redraws of the chat reuse.

(require 'goblins-acp-model)
(require 'goblins-acp-comint)
(require 'pixel-scroll)
(require 'text-property-search)
(require 'url-parse)

(declare-function make-xwidget "xwidget.c"
                  (type title width height &optional arguments buffer related))
(declare-function xwidget-put "xwidget" (xwidget propname value))
(declare-function xwidget-resize "xwidget.c" (xwidget new-width new-height))
(declare-function xwidget-live-p "xwidget.c" (object))
(declare-function kill-xwidget "xwidget.c" (xwidget))
(declare-function set-xwidget-query-on-exit-flag "xwidget.c" (xwidget flag))
(declare-function xwidget-webkit-goto-uri "xwidget.c" (xwidget uri))
(declare-function xwidget-webkit-execute-script "xwidget.c" (xwidget script &optional fun))
(declare-function xwidget-perform-lispy-event "xwidget.c" (xwidget event &optional frame))

(defun goblins-acp-embed--refresh-all (&rest _)
  "Apply changed options and themes to every chat."
  (run-at-time
   0 nil
   (lambda ()
     (dolist (buffer (buffer-list))
       (with-current-buffer buffer
         (when (derived-mode-p 'goblins-acp-comint-mode)
           (goblins-acp-embed--apply-theme)
           (goblins-acp-embed-resize)
           (goblins-acp-view--schedule)))))))

(defun goblins-acp-embed--set (symbol value)
  (set-default-toplevel-value symbol value)
  (goblins-acp-embed--refresh-all))

(defcustom goblins-acp-embed-viewer (and (featurep 'xwidget-internal) 'webkit)
  "How to show HTML pages and MCP Apps that an agent publishes.
The default is WebKit if this Emacs was built with it, and off if not.
Without a viewer the chat shows only their titles."
  :group 'goblins-acp
  :initialize #'custom-initialize-default
  :set #'goblins-acp-embed--set
  :type '(choice (const :tag "In the chat, with WebKit" webkit)
                 (const :tag "In the browser, from a button" browser)
                 (const :tag "Off" nil)))

(defcustom goblins-acp-embed-max-height '(percent . 70)
  "Maximum height of a page in the chat.  A taller page scrolls inside."
  :group 'goblins-acp
  :initialize #'custom-initialize-default
  :set #'goblins-acp-embed--set
  :type '(choice (cons :tag "Percentage of the window" :value (percent . 70)
                       (const :format "" percent)
                       (restricted-sexp :tag "Percent" :value 70 :match-alternatives
                                        ((lambda (n) (and (integerp n) (<= 1 n 100))))))
                 (cons :tag "Lines" :value (lines . 25)
                       (const :format "" lines)
                       (restricted-sexp :tag "Lines" :value 25 :match-alternatives
                                        ((lambda (n) (and (numberp n) (> n 0))))))
                 (cons :tag "Pixels" :value (pixels . 500)
                       (const :format "" pixels)
                       (restricted-sexp :tag "Pixels" :value 500 :match-alternatives
                                        ((lambda (n) (and (integerp n) (> n 0))))))
                 (const :tag "Unlimited" nil)))

(defcustom goblins-acp-embed-color-scheme 'emacs
  "Color scheme that pages are asked to use."
  :group 'goblins-acp
  :initialize #'custom-initialize-default
  :set #'goblins-acp-embed--set
  :type '(choice (const :tag "Follow Emacs" emacs) (const :tag "Follow the system" system)
                 (const light) (const dark)))

(defcustom goblins-acp-embed-auto-forward nil
  "Whether pages may forward a port to the goblin's page server without asking.
This covers only the server that Goblins runs for the chat's pages.  For a
remote Goblins server it includes the SSH tunnel from this device."
  :group 'goblins-acp
  :type 'boolean)

(defcustom goblins-acp-embed-min-retention 300
  "Seconds to keep a page that scrolled out of sight.
Later turns of yours unload it, and returning to it loads it again."
  :group 'goblins-acp
  :type '(restricted-sexp :tag "Seconds" :value 300 :match-alternatives
                          ((lambda (n) (and (numberp n) (>= n 0))))))

(defface goblins-acp-embed-focused '((t :inherit (highlight bold)))
  "The hint beside a page that receives the keyboard.
Its background also colors the border of the page."
  :group 'goblins-acp)

(defconst goblins-acp-embed--initial-height 160
  "Pixels for a page that has not reported its height.")
(defconst goblins-acp-embed--load-timeout 20
  "Seconds for a page to load before offering to retry.")
(defconst goblins-acp-embed--release-delay 30
  "Seconds without pages before an unused port forward is removed.")

(cl-defstruct goblins-acp-embed--page
  id widget key
  (status 'loading) ; or `ready' or an error message
  content ; the height the page asked for
  size ; its (WIDTH . HEIGHT) now
  turn ; the count of human turns when it loaded or last had the focus
  time)

(cl-defstruct goblins-acp-embed--link
  "How this client reaches the goblin's page server."
  server
  status ; nil, `ask', `denied', `waiting' or an error message
  mapping ; the forward made here
  tunnel ; the ssh process that leads from this device to a remote host
  seen ; whether a snapshot has shown that forward
  waiting ; functions to call with the client's origin
  browsing ; whether a browser may still use it
  timer)

(defvar-local goblins-acp-embed--pages nil "Block ID to loaded page.")
(defvar-local goblins-acp-embed--link nil)
(defvar-local goblins-acp-embed--allowed nil
  "The server whose forwards the user allowed, followed by which ones.
`host' leads from the daemon's machine to the goblin, and `device' from here to
a remote daemon's machine.")
(defvar-local goblins-acp-embed--focused nil "The page that receives the keyboard.")
(defvar-local goblins-acp-embed--unfocus nil "Function that deactivates the focus keys.")
(defvar-local goblins-acp-embed--turns 0 "Human turns that arrived while attached.")
(defvar-local goblins-acp-embed--last-turn nil)
(defvar-local goblins-acp-embed--timer nil)
(defvar-local goblins-acp-embed--hint nil "Overlay showing the focus hint.")

(defun goblins-acp-embed-init ()
  (setq goblins-acp-embed--pages (make-hash-table :test #'equal))
  (add-hook 'text-scale-mode-hook #'goblins-acp-embed-resize nil t)
  (add-hook 'window-buffer-change-functions #'goblins-acp-embed--schedule nil t))

(defun goblins-acp-embed-supported-p ()
  "Whether this chat can show pages inline."
  (and (featurep 'xwidget-internal) (display-graphic-p)))

(defun goblins-acp-embed--inline-p ()
  "Whether this chat shows pages inline."
  (and (eq goblins-acp-embed-viewer 'webkit) (goblins-acp-embed-supported-p)))

(defun goblins-acp-embed--supported-block-p (block)
  (and (equal (plist-get block :type) "html")
       ;; The path may only lead to this goblin's own page server.
       (string-match-p "\\`/embeds/[[:alnum:]]+/\\'" (or (plist-get block :path) ""))))

;;; Reaching the server

(defun goblins-acp-embed--source ()
  "Return the connected status buffer of this chat's daemon."
  (cl-find (car goblins--session-key) (goblins--connected-sources)
           :key (lambda (buffer) (buffer-local-value 'goblins--directory buffer)) :test #'equal))

(defun goblins-acp-embed--link ()
  "Return the link to the advertised server.
A new server or connection starts over, since open pages would be cut off."
  (let ((server (plist-get goblins-acp--state :embedServer)))
    (unless (equal server (and goblins-acp-embed--link
                               (goblins-acp-embed--link-server goblins-acp-embed--link)))
      (maphash (lambda (id _) (goblins-acp-embed--unload id)) goblins-acp-embed--pages)
      (goblins-acp-embed--release)
      (when server
        (setq goblins-acp-embed--link (make-goblins-acp-embed--link :server server))))
    goblins-acp-embed--link))

(defun goblins-acp-embed--port (link)
  "Return the port of LINK's server on the goblin's own loopback."
  (let ((url (url-generic-parse-url (goblins-acp-embed--link-server link))))
    (unless (and (equal (url-type url) "http") (member (url-host url) '("localhost" "127.0.0.1")))
      (user-error "Unexpected page server"))
    (url-port url)))

(defun goblins-acp-embed--forward (link)
  "Return a forward to LINK's server that exists now."
  (let* ((port (goblins-acp-embed--port link))
         (source (goblins-acp-embed--source))
         (snapshot (and source (buffer-local-value 'goblins--snapshot source)))
         (session (goblins--snapshot-session snapshot (nth 2 goblins--session-key)))
         (own (goblins-acp-embed--link-mapping link))
         (found (cl-remove-if-not
                 (lambda (m) (and (eql port (plist-get m :goblin_port))
                                  (not (goblins--port-reverse-p m))
                                  (member (goblins--port-reach-address m) '("127.0.0.1" "::1"))))
                 (append (goblins--session-forwards session)
                         (goblins--scope-forwards snapshot (plist-get session :scope))))))
    (when own
      (if (cl-find (plist-get own :host_port) found :key (lambda (m) (plist-get m :host_port)))
          (setf (goblins-acp-embed--link-seen link) t)
        ;; The answer can arrive before the snapshot that shows it.
        (if (goblins-acp-embed--link-seen link)
            (setf (goblins-acp-embed--link-mapping link) nil
                  (goblins-acp-embed--link-seen link) nil)
          (push own found))))
    (car found)))

(defun goblins-acp-embed--tunnel (link mapping)
  "Return the local port of LINK's tunnel if it leads to MAPPING."
  (when-let* ((process (goblins-acp-embed--link-tunnel link))
              ((process-live-p process))
              ((process-get process 'ready))
              ((equal (process-get process 'target) (goblins-acp-embed--target mapping))))
    (process-get process 'port)))

(defun goblins-acp-embed--target (mapping)
  (goblins--port-endpoint (goblins--port-reach-address mapping) (plist-get mapping :host_port)))

(defun goblins-acp-embed--origin (link)
  "Return the address of LINK's server on this device, or nil."
  (when-let* ((mapping (goblins-acp-embed--forward link)))
    (if (goblins--daemon-destination goblins--directory)
        (when-let* ((port (goblins-acp-embed--tunnel link mapping)))
          (format "http://localhost:%d" port))
      ;; A browser sends this name back, whichever address it connects to.
      (format "http://%s:%d"
              (if (equal (goblins--port-reach-address mapping) "::1") "[::1]" "localhost")
              (plist-get mapping :host_port)))))

(defun goblins-acp-embed--questions (link)
  "Return the forwards to LINK's server that are missing and not yet allowed."
  (unless goblins-acp-embed-auto-forward
    (let ((mapping (goblins-acp-embed--forward link)))
      (cl-set-difference
       (append (unless mapping '(host))
               (when (and (goblins--daemon-destination goblins--directory)
                          (not (and mapping (goblins-acp-embed--tunnel link mapping))))
                 '(device)))
       (when (equal (car goblins-acp-embed--allowed) (goblins-acp-embed--link-server link))
         (cdr goblins-acp-embed--allowed))))))

(defun goblins-acp-embed--allow (link &rest forwards)
  (let ((server (goblins-acp-embed--link-server link)))
    (setq goblins-acp-embed--allowed
          (cons server (cl-union forwards (when (equal server (car goblins-acp-embed--allowed))
                                            (cdr goblins-acp-embed--allowed)))))))

(defun goblins-acp-embed--with-origin (function &optional approved)
  "Call FUNCTION with the address of the page server on this device.
Without a way there, ask first unless APPROVED or the user never wants to be asked."
  (when-let* ((link (goblins-acp-embed--link)))
    (if-let* ((origin (goblins-acp-embed--origin link)))
        (progn
          (setf (goblins-acp-embed--link-status link) nil)
          (funcall function origin))
      (push function (goblins-acp-embed--link-waiting link))
      (when approved (goblins-acp-embed--allow link 'host 'device))
      (cond
       ((eq (goblins-acp-embed--link-status link) 'waiting))
       ((not (goblins-acp-embed--questions link))
        (if-let* ((mapping (goblins-acp-embed--forward link)))
            (goblins-acp-embed--make-tunnel link mapping)
          (goblins-acp-embed--make-forward link)))
       ((null (goblins-acp-embed--link-status link))
        (setf (goblins-acp-embed--link-status link) 'ask))))
    (goblins-acp-view--schedule)))

(defun goblins-acp-embed--resume (link)
  "Continue what waited for a forward of LINK."
  (setf (goblins-acp-embed--link-status link) nil)
  (let ((waiting (nreverse (goblins-acp-embed--link-waiting link))))
    (setf (goblins-acp-embed--link-waiting link) nil)
    (dolist (function waiting) (goblins-acp-embed--with-origin function)))
  ;; What waited may have gone meanwhile.
  (goblins-acp-embed--unused)
  ;; Visible pages look again once the chat is drawn.
  (goblins-acp-view--schedule))

(defun goblins-acp-embed--fail (link reason)
  (setf (goblins-acp-embed--link-status link)
        (format "Cannot forward the page server: %s" (goblins--safe reason))
        (goblins-acp-embed--link-waiting link) nil)
  (goblins-acp-view--schedule))

(defun goblins-acp-embed--make-tunnel (link mapping)
  "Lead a free port on this device to MAPPING on the remote daemon's machine."
  (goblins-acp-embed--close-tunnel link)
  (let* ((default-directory (expand-file-name "~/"))
         (buffer (current-buffer))
         (target (goblins-acp-embed--target mapping))
         (probe (make-network-process :name "goblins-port" :server t :host "127.0.0.1"
                                      :service t :noquery t))
         (port (prog1 (process-contact probe :service) (delete-process probe)))
         (output ""))
    (setf (goblins-acp-embed--link-status link) 'waiting)
    (condition-case err
        (let ((process
               (make-process
                :name "goblins-page-tunnel" :noquery t :connection-type 'pipe
                ;; A shared connection would keep the port open after this
                ;; process.  The remote command ends with our end of its input.
                :command (list (or (getenv "GOBLINS_SSH") "ssh") "-T"
                               "-o" "ControlPath=none" "-o" "ConnectTimeout=15"
                               "-o" "ClearAllForwardings=no"
                               "-L" (format "127.0.0.1:%d:%s" port target)
                               (goblins--daemon-destination goblins--directory)
                               "echo goblins-ready; read line")
                :filter
                (lambda (process text)
                  (setq output (concat output text))
                  (when (and (not (process-get process 'ready)) (buffer-live-p buffer)
                             (string-match-p "^goblins-ready\r?$" output))
                    (process-put process 'ready t)
                    (with-current-buffer buffer
                      (when (eq process (goblins-acp-embed--link-tunnel link))
                        (goblins-acp-embed--resume link)))))
                :sentinel
                (lambda (process _)
                  (when (and (not (process-live-p process)) (buffer-live-p buffer))
                    (with-current-buffer buffer
                      (when (eq process (goblins-acp-embed--link-tunnel link))
                        (setf (goblins-acp-embed--link-tunnel link) nil)
                        (maphash (lambda (id _) (goblins-acp-embed--unload id)) goblins-acp-embed--pages)
                        (goblins-acp-embed--fail
                         link (if (process-get process 'ready) "the SSH connection was lost"
                                (or (car (last (split-string output "[\r\n]+" t)))
                                    "SSH did not connect"))))))))))
          (process-put process 'port port)
          (process-put process 'target target)
          (setf (goblins-acp-embed--link-tunnel link) process))
      (file-error (goblins-acp-embed--fail link (error-message-string err))))))

(defun goblins-acp-embed--close-tunnel (link)
  (when-let* ((process (goblins-acp-embed--link-tunnel link)))
    (setf (goblins-acp-embed--link-tunnel link) nil)
    (delete-process process)))

(defun goblins-acp-embed--make-forward (link)
  "Forward a free port on the daemon's machine to LINK's server."
  (let* ((source (goblins-acp-embed--source))
         (session (nth 2 goblins--session-key))
         (buffer (current-buffer))
         (fail (lambda (err)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (goblins-acp-embed--fail link (or (plist-get err :message) "no answer")))))))
    (if (not source)
        (funcall fail '(:message "not connected to the Goblins server"))
      (setf (goblins-acp-embed--link-status link) 'waiting)
      (goblins--rpc-async
       (buffer-local-value 'goblins--connection source) 'ports.forward
       (list :session session :specs (vector (format "0:%d" (goblins-acp-embed--port link))))
       :success-fn
       (lambda (result)
         (let ((mapping (aref (plist-get result :mappings) 0)))
           (if (not (and (buffer-live-p buffer)
                         (eq link (buffer-local-value 'goblins-acp-embed--link buffer))))
               (goblins-acp-embed--remove source session mapping)
             (with-current-buffer buffer
               (setf (goblins-acp-embed--link-mapping link) mapping)
               (goblins-acp-embed--resume link)))))
       :error-fn fail :timeout-fn (lambda () (funcall fail nil))))))

(defun goblins-acp-embed--remove (source session mapping)
  (when (and (buffer-live-p source) (buffer-local-value 'goblins--connection source))
    (goblins--rpc-async
     (buffer-local-value 'goblins--connection source) 'ports.remove
     (list :session session :direction "forward"
           :selectors (vector (goblins--port-endpoint (plist-get mapping :host_address)
                                                      (plist-get mapping :host_port)))))))

(defun goblins-acp-embed--release ()
  "Forget the link and remove the forwards that this chat made."
  (when-let* ((link goblins-acp-embed--link))
    (goblins-acp-embed--close-tunnel link)
    (when (goblins-acp-embed--link-timer link) (cancel-timer (goblins-acp-embed--link-timer link)))
    (when-let* ((mapping (goblins-acp-embed--link-mapping link)))
      (let* ((source (goblins-acp-embed--source)) (session (nth 2 goblins--session-key))
             (now (and source (cl-find-if
                                   (lambda (m)
                                     (and (not (goblins--port-reverse-p m))
                                          (equal (plist-get m :host_address) (plist-get mapping :host_address))
                                          (eql (plist-get m :host_port) (plist-get mapping :host_port))))
                                   (goblins--session-forwards
                                    (goblins--snapshot-session
                                     (buffer-local-value 'goblins--snapshot source) session))))))
        ;; The user may have given the port to something else meanwhile.
        (when (or (not now) (eql (plist-get now :goblin_port) (plist-get mapping :goblin_port)))
          (goblins-acp-embed--remove source session mapping))))
    (setq goblins-acp-embed--link nil)))

(defun goblins-acp-embed--unused ()
  "Release the forward a while from now unless something uses it again."
  (when-let* ((link goblins-acp-embed--link)
              ((or (goblins-acp-embed--link-mapping link) (goblins-acp-embed--link-tunnel link)))
              (buffer (current-buffer)))
    (when (goblins-acp-embed--link-timer link) (cancel-timer (goblins-acp-embed--link-timer link)))
    (setf (goblins-acp-embed--link-timer link)
          (run-at-time
           goblins-acp-embed--release-delay nil
           (lambda ()
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (setf (goblins-acp-embed--link-timer link) nil)
                 (when (and (eq link goblins-acp-embed--link)
                            (hash-table-empty-p goblins-acp-embed--pages)
                            (not (goblins-acp-embed--link-browsing link)))
                   (let ((status (goblins-acp-embed--link-status link)))
                     (if (eq status 'waiting)
                         ;; Signing in to SSH can take the user a while.
                         (goblins-acp-embed--unused)
                       (goblins-acp-embed--release)
                       ;; An error stays until the user retries.
                       (when (stringp status)
                         (setq goblins-acp-embed--link
                               (make-goblins-acp-embed--link
                                :server (goblins-acp-embed--link-server link) :status status)))))))))))))

(defun goblins-acp-embed--connect (block function &optional approved)
  "Call FUNCTION with the address of BLOCK's page and a ticket for it."
  (let ((id (plist-get block :id)) (path (plist-get block :path)))
    (goblins-acp-embed--with-origin
     (lambda (origin)
       (goblins-acp-view--request
        "connect" (list :id id :origin origin)
        (lambda (result) (funcall function (concat origin path) (plist-get result :ticket)))
        (lambda (err)
          (if-let* ((page (gethash id goblins-acp-embed--pages)))
              (setf (goblins-acp-embed--page-status page) (goblins--safe (plist-get err :message)))
            (goblins-acp--report err)))))
     approved)))

(defun goblins-acp-embed--browse (block)
  "Open BLOCK's page in the browser.  The click also allows a port forward."
  (goblins-acp-embed--connect
   block
   (lambda (url ticket)
     (when goblins-acp-embed--link
       (setf (goblins-acp-embed--link-browsing goblins-acp-embed--link) t))
     (browse-url (if ticket (concat url "#ticket=" ticket) url)))
   t))

(defun goblins-acp-embed--tell (block)
  "Add a note to the draft that BLOCK cannot be shown here."
  (goto-char (point-max))
  (unless (string-empty-p (goblins-acp-comint--draft)) (insert "\n"))
  (insert (format "This client cannot display the HTML embed “%s” inline."
                  (goblins--safe (plist-get block :text)))))

;;; Pages

(defun goblins-acp-embed--color-scheme ()
  (pcase goblins-acp-embed-color-scheme
    ('emacs (pcase (frame-parameter nil 'background-mode)
              ((and mode (or 'light 'dark)) (symbol-name mode))
              (_ "system")))
    (scheme (symbol-name scheme))))

(defun goblins-acp-embed--script (page function &rest arguments)
  "Call the wrapper's FUNCTION with ARGUMENTS once PAGE has loaded."
  (when (and (eq (goblins-acp-embed--page-status page) 'ready)
             (xwidget-live-p (goblins-acp-embed--page-widget page)))
    (xwidget-webkit-execute-script
     (goblins-acp-embed--page-widget page)
     (format "goblins.%s(%s)" function (mapconcat #'json-serialize arguments ",")))))

(defun goblins-acp-embed--apply-theme ()
  (maphash (lambda (_ page)
             (goblins-acp-embed--script page "theme" (goblins-acp-embed--color-scheme)))
           goblins-acp-embed--pages))

(defun goblins-acp-embed--limit (window)
  "Return the maximum page height in WINDOW in pixels, or nil."
  (pcase goblins-acp-embed-max-height
    (`(percent . ,n) (/ (* n (window-body-height window t)) 100))
    (`(lines . ,n) (round (* n (with-selected-window window (default-line-height)))))
    (`(pixels . ,n) n)))

(defun goblins-acp-embed--size (page)
  "Return the (WIDTH . HEIGHT) for PAGE in the first window of this chat."
  (let* ((window (or (get-buffer-window nil t) (selected-window)))
         (height (or (goblins-acp-embed--page-content page) goblins-acp-embed--initial-height))
         (limit (goblins-acp-embed--limit window)))
    ;; A full-width glyph would wrap onto a line of its own.
    (cons (max 50 (- (window-body-width window t) (* 2 (frame-char-width (window-frame window)))))
          (max 20 (if limit (min height limit) height)))))

(defun goblins-acp-embed-resize (&rest _)
  "Fit every loaded page to the window without reloading it."
  (when (get-buffer-window nil t)
    (maphash
     (lambda (_ page)
       (when-let* ((widget (goblins-acp-embed--page-widget page)))
         (let ((size (goblins-acp-embed--size page)))
           (unless (equal size (goblins-acp-embed--page-size page))
             (setf (goblins-acp-embed--page-size page) size)
             (goblins-acp-embed--resize-widget page widget size)))))
     goblins-acp-embed--pages)))

(defun goblins-acp-embed--resize-widget (page widget size)
  "Resize WIDGET of PAGE to SIZE."
  (if (not (featurep 'pgtk))
      (xwidget-resize widget (car size) (cdr size))
    ;; A pgtk Emacs draws a page that grew only as far as its old height, until
    ;; the next change of its size.
    (xwidget-resize widget (car size) (1- (cdr size)))
    (run-at-time 0.1 nil
                 (lambda ()
                   (when (and (xwidget-live-p widget)
                              (eq size (goblins-acp-embed--page-size page)))
                     (xwidget-resize widget (car size) (cdr size)))))))

(defun goblins-acp-embed--load (block)
  "Load BLOCK's page unless it is loaded or its server needs a decision."
  (let ((id (plist-get block :id)))
    (when-let* (((not (gethash id goblins-acp-embed--pages)))
                ((goblins-acp-embed--supported-block-p block))
                (link (goblins-acp-embed--link))
                ((not (goblins-acp-embed--link-status link))))
      (let ((page (make-goblins-acp-embed--page
                   :id id :turn goblins-acp-embed--turns :time (float-time)
                   :key (secure-hash 'sha256 (format "%s%s%s" id (random) (float-time))))))
        (puthash id page goblins-acp-embed--pages)
        (goblins-acp-embed--connect
         block
         (lambda (url ticket)
           (when (eq page (gethash id goblins-acp-embed--pages))
             (goblins-acp-embed--open page url ticket))))
        ;; A page that waits for the forward is not loading yet.
        (when (goblins-acp-embed--link-status link)
          (remhash id goblins-acp-embed--pages)
          (setf (goblins-acp-embed--link-waiting link) nil))))))

(defun goblins-acp-embed--open (page url ticket)
  (let* ((size (goblins-acp-embed--size page))
         (buffer (current-buffer))
         (widget (make-xwidget 'webkit "Goblins page" (car size) (cdr size) nil buffer)))
    (set-xwidget-query-on-exit-flag widget nil)
    (xwidget-put widget 'callback
                 (lambda (_ type)
                   (when (and (eq type 'decide-policy) (buffer-live-p buffer))
                     (goblins-acp-embed--message buffer page (nth 3 last-input-event)))))
    (setf (goblins-acp-embed--page-widget page) widget
          (goblins-acp-embed--page-size page) size)
    ;; WebKit does not report that the page's address cannot be reached.
    (run-at-time goblins-acp-embed--load-timeout nil
                 (lambda ()
                   (when (and (buffer-live-p buffer)
                              (eq 'loading (goblins-acp-embed--page-status page)))
                     (with-current-buffer buffer
                       (setf (goblins-acp-embed--page-status page) "This page did not load.")
                       (goblins-acp-view--schedule)))))
    (xwidget-webkit-goto-uri
     widget (format "%s#inline=%s&theme=%s%s" url (goblins-acp-embed--page-key page)
                    (goblins-acp-embed--color-scheme) (if ticket (concat "&ticket=" ticket) "")))))

(defun goblins-acp-embed--message (buffer page uri)
  "Handle what the wrapper of PAGE in BUFFER told us through URI."
  (when (and (stringp uri)
             (string-match (concat "#goblins:" (regexp-quote (goblins-acp-embed--page-key page))
                                   ":[0-9]+:\\([a-z]+\\)\\(?::\\(-?[0-9]+\\)\\)?\\(?::\\([0-9]+\\)\\)?\\'")
                           uri))
    (let ((event (match-string 1 uri))
          (value (string-to-number (or (match-string 2 uri) "0")))
          (width (string-to-number (or (match-string 3 uri) "0"))))
      (with-current-buffer buffer
        (when (eq page (gethash (goblins-acp-embed--page-id page) goblins-acp-embed--pages))
          (pcase event
            ("loaded"
             (unless (eq (goblins-acp-embed--page-status page) 'ready)
               (setf (goblins-acp-embed--page-status page) 'ready
                     (goblins-acp-embed--page-time page) (float-time))
               (goblins-acp-view--schedule)))
            ("failed"
             (setf (goblins-acp-embed--page-status page) "This page could not be loaded.")
             (goblins-acp-view--schedule))
            ("height"
             (when (and (> value 0) (> width 0))
               (setf (goblins-acp-embed--page-content page)
                     (ceiling (* value (car (goblins-acp-embed--page-size page))) width))
               (goblins-acp-embed-resize)
               ;; Emacs would scroll past a page that pushes the draft out of view.
               (dolist (window (get-buffer-window-list nil nil t))
                 (with-selected-window window (goblins-acp-view--show-draft)))))
            ("focus" (goblins-acp-embed-focus page))
            ("wheel" (goblins-acp-embed--scroll value))))))))

(defun goblins-acp-embed--scroll (pixels)
  "Scroll the conversation for a wheel movement of PIXELS over a page."
  (when-let* ((window (get-buffer-window nil t)))
    (with-selected-window window
      (let* ((limit (max 1 (/ (window-body-height nil t) 2)))
             (step (min limit (abs pixels))))
        (condition-case nil
            (if (> pixels 0)
                (pixel-scroll-precision-scroll-down step)
              (unless (zerop step) (pixel-scroll-precision-scroll-up step)))
          ((beginning-of-buffer end-of-buffer) nil))))))

(defun goblins-acp-embed--unload (id)
  "Discard the browser of page ID.  Its place in the chat stays."
  (when-let* ((page (gethash id goblins-acp-embed--pages)))
    (when (eq page goblins-acp-embed--focused) (goblins-acp-embed-release t))
    (remhash id goblins-acp-embed--pages)
    (when-let* ((widget (goblins-acp-embed--page-widget page)))
      (when (xwidget-live-p widget)
        ;; Killing cannot wait for an answer, so this is a best effort.
        (goblins-acp-embed--script page "close")
        (kill-xwidget widget)))
    (goblins-acp-embed--unused)
    (goblins-acp-view--schedule)))

(defun goblins-acp-embed--retry (block)
  "Try BLOCK's page again after an error or a refused forward."
  (goblins-acp-embed--unload (plist-get block :id))
  (when-let* ((link (goblins-acp-embed--link)))
    (setf (goblins-acp-embed--link-status link) nil)
    ;; Retrying after a refusal is the decision to allow it.
    (goblins-acp-embed--with-origin #'ignore t))
  (goblins-acp-view--schedule))

;;; Drawing

(defun goblins-acp-embed-view (block)
  "Describe how BLOCK is shown now, so that its row is redrawn on a change."
  (let* ((page (gethash (plist-get block :id) goblins-acp-embed--pages))
         (status (and page (goblins-acp-embed--page-status page)))
         (link (and goblins-acp-embed--link (goblins-acp-embed--link-status goblins-acp-embed--link))))
    (cond
     ((not (and goblins-acp-embed-viewer (goblins-acp-embed--supported-block-p block))) 'inert)
     ((not (goblins-acp-embed--inline-p))
      (cond ((stringp link) link)
            ((eq goblins-acp-embed-viewer 'browser) 'browser)
            (t 'unsupported)))
     ((stringp status) status)
     ((and page (goblins-acp-embed--page-widget page))
      (list status (goblins-acp-embed--page-widget page)))
     ((eq link 'ask)
      (let ((questions (goblins-acp-embed--questions goblins-acp-embed--link)))
        (if questions (cons 'ask questions) 'loading)))
     (link link)
     (t 'loading))))

(defun goblins-acp-embed-draw (block)
  "Insert BLOCK, whose `:view' comes from `goblins-acp-embed-view'."
  (let* ((id (plist-get block :id)) (view (plist-get block :view)) (start (point)))
    (cl-flet ((button (label function)
                (insert "  ")
                (goblins-acp-comint--button label (lambda (_) (funcall function block))
                                            (list 'embed id label)))
              (note (text) (insert "\n  " (propertize text 'face 'shadow))))
      (insert "  " (propertize (goblins--safe (plist-get block :text)) 'face 'bold))
      (unless (eq view 'inert)
        (unless (eq (car-safe view) 'ask) (button "Open in browser" #'goblins-acp-embed--browse)))
      ;; The focus hint appears at the end of this line.
      (put-text-property start (point) 'goblins-embed-title id)
      (pcase view
        ('inert nil)
        ((or 'browser 'unsupported)
         (when (eq view 'unsupported) (note "HTML pages cannot be shown in the chat here."))
         (button "Tell the agent" #'goblins-acp-embed--tell))
        (`(ask . ,questions)
         (if (not (goblins--daemon-destination goblins--directory))
             (progn
               (note "Showing this page forwards a port on this computer to the goblin.")
               (button "Allow" #'goblins-acp-embed--retry))
           (let ((host (goblins--safe (goblins--daemon-name goblins--directory))))
             (note (format "Showing this page forwards a port on %s."
                           (string-join (append (when (memq 'host questions) (list host))
                                                (when (memq 'device questions) '("this computer")))
                                        " and one on ")))
             (pcase-dolist (`(,forward . ,machine) `((host . ,host) (device . "this computer")))
               (when (memq forward questions)
                 (button (format "Allow on %s" machine)
                         ;; The page loads by itself once nothing is left to ask.
                         (lambda (_)
                           (when goblins-acp-embed--link
                             (goblins-acp-embed--allow goblins-acp-embed--link forward))
                           (goblins-acp-view--schedule)))))))
         (button "Deny" (lambda (_)
                          (when goblins-acp-embed--link
                            (setf (goblins-acp-embed--link-status goblins-acp-embed--link) 'denied))
                          (goblins-acp-view--schedule))))
        ('denied
         (note "The port forward for this page was denied.")
         (button "Retry" #'goblins-acp-embed--retry))
        ((pred stringp)
         (note view)
         (button "Retry" #'goblins-acp-embed--retry))
        (`(,status ,widget)
         (unless (eq status 'ready) (note "Loading…"))
         (insert "\n")
         (insert-text-button
          " " 'face 'default 'keymap goblins-acp-comint--button-map
          'goblins-embed id
          'action (lambda (_) (goblins-acp-embed-focus (gethash id goblins-acp-embed--pages))))
         (put-text-property (1- (point)) (point) 'display (list 'xwidget :xwidget widget)))
        (_ (note "Loading…"))))
    (insert "\n\n")))

;;; Loading and retention

(defun goblins-acp-embed--schedule (&rest _)
  "Look for visible pages once redisplay has settled."
  (unless goblins-acp-embed--timer
    (setq goblins-acp-embed--timer
          (run-at-time 0.05 nil
                       (lambda (buffer)
                         (when (buffer-live-p buffer)
                           (with-current-buffer buffer
                             (setq goblins-acp-embed--timer nil)
                             (goblins-acp-embed--load-visible))))
                       (current-buffer)))))

(defun goblins-acp-embed--rows ()
  "Return the embeds in the transcript, each with its start and end."
  (cl-loop for ((row . pos) next) on goblins-acp-view--rows
           when (and (eq (car row) 'block) (equal (plist-get (cadr row) :kind) "embed"))
           collect (list (cadr row) (marker-position pos)
                         (marker-position (if next (cdr next) goblins-acp-comint--panel)))))

(defun goblins-acp-embed--load-visible ()
  (when (and goblins-acp--seq (goblins-acp-embed--inline-p))
    (let ((windows (get-buffer-window-list nil nil 'visible)))
      (pcase-dolist (`(,block ,start ,end) (and windows (goblins-acp-embed--rows)))
        (when (cl-some (lambda (window)
                         (and (< start (window-end window t)) (> end (window-start window))))
                       windows)
          (goblins-acp-embed--load block))))))

(defun goblins-acp-embed-sync ()
  "Follow the conversation after its rows were drawn."
  (when goblins-acp--seq
    (when-let* ((link (goblins-acp-embed--link))
                ((eq (goblins-acp-embed--link-status link) 'ask))
                ((not (goblins-acp-embed--questions link))))
      ;; Something else made the forward, or the option changed.
      (setf (goblins-acp-embed--link-status link) nil))
    (unless (eq goblins-acp-embed-viewer 'webkit)
      (maphash (lambda (id _) (goblins-acp-embed--unload id)) goblins-acp-embed--pages))
    (when-let* ((turn (cl-find "human" goblins-acp--turns :from-end t
                               :key (lambda (turn) (plist-get turn :kind)) :test #'equal))
                (id (goblins-acp--id turn)))
      (unless (equal id goblins-acp-embed--last-turn)
        (when (prog1 goblins-acp-embed--last-turn (setq goblins-acp-embed--last-turn id))
          (cl-incf goblins-acp-embed--turns)
          (goblins-acp-embed--unload-old))))
    (goblins-acp-embed--draw-hint)
    (goblins-acp-embed--schedule)))

(defun goblins-acp-embed--unload-old ()
  "Discard pages that a new human turn has left behind."
  (when-let* ((windows (get-buffer-window-list nil nil 'visible)))
    (let ((rows (goblins-acp-embed--rows)) old)
      (maphash
       (lambda (id page)
         (let ((row (cl-find id rows :key (lambda (row) (plist-get (car row) :id)) :test #'equal)))
           (when (and (not (eq page goblins-acp-embed--focused))
                      (> goblins-acp-embed--turns (goblins-acp-embed--page-turn page))
                      (>= (- (float-time) (goblins-acp-embed--page-time page))
                          goblins-acp-embed-min-retention)
                      (or (not row)
                          (cl-every (lambda (window) (<= (nth 2 row) (window-start window))) windows)))
             (push id old))))
       goblins-acp-embed--pages)
      (mapc #'goblins-acp-embed--unload old))))

(defun goblins-acp-embed-close ()
  "Discard every page and release the forward."
  (when goblins-acp-embed--timer (cancel-timer goblins-acp-embed--timer))
  (setq goblins-acp-embed--timer nil)
  (maphash (lambda (id _) (goblins-acp-embed--unload id)) goblins-acp-embed--pages)
  (goblins-acp-embed--release))

;;; Keyboard focus

(defun goblins-acp-embed--find (property id)
  "Return where PROPERTY is ID in the transcript."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((match (text-property-search-forward property id #'equal)))
      (prop-match-beginning match))))

(defun goblins-acp-embed--draw-hint ()
  "Show beside the focused page's title how to leave it."
  (when goblins-acp-embed--hint (delete-overlay goblins-acp-embed--hint))
  (setq goblins-acp-embed--hint nil)
  (when-let* ((page goblins-acp-embed--focused)
              (start (goblins-acp-embed--find 'goblins-embed-title (goblins-acp-embed--page-id page))))
    (let ((end (next-single-property-change start 'goblins-embed-title)))
      (setq goblins-acp-embed--hint (make-overlay (1- end) end))
      (overlay-put goblins-acp-embed--hint 'after-string
                   (concat "  " (propertize " Focused · C-g to exit " 'face 'goblins-acp-embed-focused))))))

(defvar-keymap goblins-acp-embed--focus-map
  :doc "Keys while a page has the keyboard."
  "C-g" #'goblins-acp-embed-release
  "<t>" #'goblins-acp-embed--pass)

(defun goblins-acp-embed--accent ()
  "Return the focus color as CSS."
  (let ((color (face-background 'goblins-acp-embed-focused nil t)))
    (apply #'format "#%02x%02x%02x"
           (mapcar (lambda (part) (ash part -8))
                   (or (and (stringp color) (color-values color)) '(0 30583 52428))))))

(defun goblins-acp-embed-focus (page)
  "Send the keyboard to PAGE until \\`C-g' or a click elsewhere."
  (when (and page (not (eq page goblins-acp-embed--focused))
             (eq (goblins-acp-embed--page-status page) 'ready))
    (when goblins-acp-embed--focused (goblins-acp-embed-release t))
    (when-let* ((window (get-buffer-window nil t))) (select-window window))
    (setq goblins-acp-embed--focused page)
    (setf (goblins-acp-embed--page-turn page) goblins-acp-embed--turns
          (goblins-acp-embed--page-time page) (float-time))
    (goblins-acp-embed--script page "focus" t (goblins-acp-embed--accent))
    (goblins-acp-embed--draw-hint)
    (let ((buffer (current-buffer)))
      (setq goblins-acp-embed--unfocus (set-transient-map
       goblins-acp-embed--focus-map
       (lambda () (and (eq buffer (window-buffer)) (eq page goblins-acp-embed--focused)))
       (lambda ()
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (eq page goblins-acp-embed--focused) (goblins-acp-embed-release t))))))))))

(defun goblins-acp-embed-release (&optional stay)
  "Take the keyboard back from the page and put point on it, unless STAY."
  (interactive)
  (when-let* ((page goblins-acp-embed--focused))
    (setq goblins-acp-embed--focused nil)
    (funcall goblins-acp-embed--unfocus)
    (goblins-acp-embed--script page "focus" :false "")
    (goblins-acp-embed--draw-hint)
    (unless stay
      (when-let* ((pos (goblins-acp-embed--find 'goblins-embed (goblins-acp-embed--page-id page))))
        (goto-char pos)))))

(defun goblins-acp-embed--pass ()
  "Give the last key to the focused page, or follow a click outside it."
  (interactive)
  (cond
   ((and goblins-acp-embed--focused
         (or (integerp last-input-event) (symbolp last-input-event)))
    (xwidget-perform-lispy-event (goblins-acp-embed--page-widget goblins-acp-embed--focused)
                                 last-input-event))
   (t
    ;; Also when another window took over, since the focus keys are off now.
    (goblins-acp-embed-release t)
    (push last-input-event unread-command-events))))

(add-hook 'enable-theme-functions #'goblins-acp-embed--refresh-all)
(add-hook 'disable-theme-functions #'goblins-acp-embed--refresh-all)

(provide 'goblins-acp-embed)
;;; goblins-acp-embed.el ends here
