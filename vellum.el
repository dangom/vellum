;;; vellum.el --- A native PDF view for macOS, with SyncTeX -*- lexical-binding: t; -*-

;; Author: Daniel Gomez
;; Version: 0.1
;; Package-Requires: ((emacs "29.1"))
;; Keywords: files, tex, multimedia
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Vellum shows a PDF in an Emacs window through a WebKit view laid over it.
;; Scrolling and pinch-zoom are the system's own; the keyboard never leaves
;; Emacs, so the PDF buffer has ordinary keys.
;;
;; A dynamic module (vellum-module.dylib, built with `make') owns the view.
;; The viewer inside it is pdf.js, in web/.  This file is the mode: it keeps
;; the view over its window, speaks to the viewer, and runs SyncTeX.
;;
;;   (add-to-list 'auto-mode-alist '("\\.pdf\\'" . vellum-mode))
;;   (with-eval-after-load 'tex (vellum-auctex-setup))
;;
;; From a TeX buffer, `vellum-forward-search' shows where point is in the
;; PDF.  In the PDF, a double click or a command-click goes to the source.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'filenotify)
(require 'subr-x)
(require 'imenu)

(defgroup vellum nil
  "A native PDF view for macOS, with SyncTeX."
  :group 'files)

(defconst vellum-directory
  (let* ((loaded (or load-file-name buffer-file-name))
         (source (concat (file-name-sans-extension loaded) ".el")))
    ;; A package manager may load a compiled copy from a build directory
    ;; holding only a link to this file; follow it back to the checkout.
    (file-name-directory
     (file-truename (if (file-exists-p source) source loaded))))
  "Where Vellum lives: the module and the viewer are found from here.")

(defcustom vellum-synctex-program "synctex"
  "The SyncTeX command-line tool."
  :type 'string)

(defcustom vellum-default-scale "page-width"
  "The scale a PDF opens at: page-width, page-fit, auto, or a number."
  :type 'string)

(defcustom vellum-places-file (locate-user-emacs-file "vellum-places.eld")
  "Where the place last read in each PDF is remembered."
  :type 'file)

(defcustom vellum-display-buffer-action
  '((display-buffer-reuse-window display-buffer-in-direction)
    (direction . right)
    (window-width . 0.5)
    (inhibit-same-window . t))
  "How `vellum-forward-search' shows a PDF that is not yet on screen."
  :type 'sexp)

(defcustom vellum-pdf-function #'vellum-pdf-for-buffer
  "Function returning the PDF built from the current source buffer."
  :type 'function)

(defcustom vellum-trim-margins nil
  "Whether a PDF opens with its margins trimmed away.
\\<vellum-mode-map>\\[vellum-trim-margins] turns trimming on and off in a buffer."
  :type 'boolean)

(defcustom vellum-dark-pages nil
  "Whether pages are shown dark.
Their white turns the theme's background and their black its
foreground; colours keep their hue.  `auto' shows them dark whenever
the theme is.
\\<vellum-mode-map>\\[vellum-dark-pages] turns it on and off in a buffer."
  :type '(choice (const :tag "As printed" nil)
                 (const :tag "Dark" t)
                 (const :tag "Dark when the theme is" auto)))

(defcustom vellum-spread 'none
  "How pages are laid out: one to a row, or two side by side.
`odd' sets them in pairs from the first page; `even' puts the first
page alone and pairs the rest, as a book opens."
  :type '(choice (const :tag "One page to a row" none)
                 (const :tag "Pairs from the first page" odd)
                 (const :tag "First page alone, then pairs" even)))

(defcustom vellum-send-function #'vellum-send-to-kill-ring
  "Function the region is sent to from caret mode, as `vellum-send' does.
It is called with BEG and END in a temporary buffer holding where the
text is from (\"doc.pdf, p. 4:\") and, on the next line, the text, its
lines joined.  A function made for sending a region elsewhere, such as an
agent's prompt, will do."
  :type 'function)

(defcustom vellum-click-places-caret t
  "Whether a click in a PDF puts a caret there, turning on caret mode.
A stroke of the mouse then makes the region.  Escape takes the caret away."
  :type 'boolean)

(defcustom vellum-caret-line t
  "Whether caret mode marks the caret's line, to read by, as with a ruler."
  :type 'boolean)

(defcustom vellum-thumbnails nil
  "Whether a PDF opens with its pages in a column of thumbnails beside it."
  :type 'boolean)

(defcustom vellum-highlight-color "#ffe45c"
  "The colour of a new highlight."
  :type 'color)

(defcustom vellum-hint-characters "asdfghjkl"
  "The characters labels are made of, for following a link by keyboard."
  :type 'string)

(defvar vellum-after-load-hook nil
  "Run in a PDF's buffer each time the viewer has shown the file anew.")

(defvar-local vellum-pdf-file nil
  "The PDF this source buffer builds, when it can't be guessed.")
(put 'vellum-pdf-file 'safe-local-variable #'stringp)


;;; The module and its channel

;; A PDF buffer has a view for each window showing it, so a split shows the
;; PDF on both sides, each with its own place and zoom.  While the buffer is
;; out of sight, one view is kept, hidden, to show it again at once.
(cl-defstruct (vellum--view (:constructor vellum--view-make) (:copier nil))
  id buffer window ready queue place loaded after-load)

(defvar vellum--views (make-hash-table :test #'equal)
  "The live views: id to `vellum--view'.")
(defvar vellum--buffers nil
  "The buffers in Vellum mode.")
(defvar vellum--counter 0)
(defvar vellum--channel nil
  "The pipe the viewers write their messages to.")

(defvar-local vellum--watch nil)
(defvar-local vellum--reload-timer nil)
(defvar-local vellum--retries 0)
(defvar-local vellum--outline nil)
(defvar-local vellum--query nil)
(defvar-local vellum--title nil
  "The PDF's title, from its metadata, once loaded.")
(defvar-local vellum--pending-place nil
  "A place to go to once the buffer's view is in its window.")
(defvar-local vellum--text nil
  "The text of each page, a vector, as the viewer last gave it.")
(defvar-local vellum--trim nil
  "Whether this buffer's PDF is shown with its margins trimmed.")
(defvar-local vellum--dark nil
  "Whether this buffer's PDF is shown dark: nil, t, or `auto'.")
(defvar-local vellum--thumbs nil
  "Whether this buffer's PDF shows the column of thumbnails.")
(defvar-local vellum--spread 'none
  "How this buffer's PDF lays out its pages: none, odd or even.")
(defvar-local vellum--caret-stale nil
  "Whether the buffer's text, in caret mode, is that of a file since rewritten.")
(defvar vellum-caret-mode)
(defvar-local vellum--caret-start nil
  "Where point was when caret mode began, till the viewer says where to start.")
(defvar-local vellum--unsaved 0
  "How many changes to the PDF's annotations are not yet saved.")
(defvar-local vellum--saved-bytes nil
  "The PDF as the viewer last wrote it out, base64, or an error.")
(defvar vellum--caret-placed nil
  "Non-nil while caret mode is turned on by a click, which says where.")
(defvar-local vellum--hints nil
  "The links labelled in view, as the viewer last listed them.")

(declare-function vellum-module-create "vellum-module")
(declare-function vellum-module-place "vellum-module")
(declare-function vellum-module-hide "vellum-module")
(declare-function vellum-module-destroy "vellum-module")
(declare-function vellum-module-allow "vellum-module")
(declare-function vellum-module-eval "vellum-module")
(declare-function vellum-module-snapshot "vellum-module")

(defun vellum--module-file ()
  (expand-file-name "vellum-module.dylib" vellum-directory))

(defun vellum--ensure-module ()
  "Load the module, building it first if it is missing or older than its source."
  (unless (featurep 'vellum-module)
    (unless (eq window-system 'ns)
      (user-error "Vellum needs a graphical Emacs on macOS"))
    (let ((module (vellum--module-file))
          (source (expand-file-name "src/vellum-module.m" vellum-directory)))
      (when (or (not (file-exists-p module))
                (file-newer-than-file-p source module))
        (message "Vellum: building the module...")
        (let ((default-directory vellum-directory))
          (unless (zerop (call-process "make" nil "*vellum-build*" nil))
            (pop-to-buffer "*vellum-build*")
            (error "Vellum: the module failed to build"))))
      (module-load module))))

(defun vellum--channel ()
  (if (process-live-p vellum--channel)
      vellum--channel
    (setq vellum--channel
          (make-pipe-process :name "vellum"
                             :buffer nil
                             :noquery t
                             :coding 'utf-8
                             :filter #'vellum--filter))))

(defvar vellum--chunks nil
  "The start of a message still being received, as chunks, the last first.")

(defun vellum--filter (_process output)
  ;; A message may come in many pieces (a document's text does): they wait
  ;; in a list until the line is whole, not copied into a growing string.
  (if (not (string-search "\n" output))
      (push output vellum--chunks)
    (let* ((lines (split-string (apply #'concat (nreverse (cons output vellum--chunks))) "\n"))
           (complete (butlast lines))
           (rest (car (last lines))))
      (setq vellum--chunks (and (not (string-empty-p rest)) (list rest)))
      (dolist (line complete)
        (unless (string-empty-p line)
          (condition-case err
              (let* ((message (json-parse-string line :object-type 'alist
                                                 :array-type 'list
                                                 :null-object nil
                                                 :false-object nil))
                     (view (gethash (alist-get 'id message) vellum--views)))
                (when (and view (buffer-live-p (vellum--view-buffer view)))
                  (with-current-buffer (vellum--view-buffer view)
                    (vellum--receive view (intern (alist-get 'type message)) message))))
            (error (message "Vellum: %s" (error-message-string err)))))))))


;;; Views

(defun vellum--buffer-views (&optional buffer)
  "The views of BUFFER, by default the current one."
  (let ((buffer (or buffer (current-buffer)))
        views)
    (maphash (lambda (_id view)
               (when (eq (vellum--view-buffer view) buffer) (push view views)))
             vellum--views)
    views))

(defun vellum--view (&optional buffer)
  "The view that commands in BUFFER speak to.
That is the selected window's, else the one over the window used most
recently, else the hidden one."
  (let ((views (vellum--buffer-views buffer)))
    (or (cl-find (selected-window) views :key #'vellum--view-window)
        (car (sort (cl-remove-if-not
                    (lambda (view) (window-live-p (vellum--view-window view)))
                    views)
                   (lambda (a b) (> (window-use-time (vellum--view-window a))
                                    (window-use-time (vellum--view-window b))))))
        (car views))))

(defun vellum--place (&optional view)
  "Where VIEW (by default the current one) is, in terms that can be restored."
  (when-let* ((view (or view (vellum--view)))
              (place (vellum--view-place view)))
    (cl-loop for key in '(page top left scale)
             collect (cons key (alist-get key place)))))

(defun vellum--send (view function &rest args)
  "Call the viewer's FUNCTION with ARGS in VIEW."
  (let ((script (format "vellum.%s(%s);0" function
                        (mapconcat #'json-encode args ","))))
    (if (vellum--view-ready view)
        (vellum-module-eval (vellum--view-id view) script)
      (setf (vellum--view-queue view)
            (append (vellum--view-queue view) (list script))))))

(defun vellum--js (function &rest args)
  "Call the viewer's FUNCTION with ARGS in the current PDF buffer's view."
  (when-let* ((view (vellum--view)))
    (apply #'vellum--send view function args)))

(defun vellum--js-all (function &rest args)
  "Call the viewer's FUNCTION with ARGS in every view of the current buffer."
  (dolist (view (vellum--buffer-views))
    (apply #'vellum--send view function args)))

(defun vellum--initial-place ()
  "Where a new view of the current buffer opens: where the reader is."
  (or (vellum--place)
      (gethash buffer-file-name (vellum--places))
      `((page . 1) (top . 0) (scale . ,vellum-default-scale))))

(defun vellum--create-view (window place)
  "A new view of the current buffer's file over WINDOW (or none), at PLACE."
  (let ((view (vellum--view-make :id (format "v%d" (cl-incf vellum--counter))
                                 :buffer (current-buffer)
                                 :window window)))
    (puthash (vellum--view-id view) view vellum--views)
    (vellum-module-create (vellum--view-id view)
                          (expand-file-name "web" vellum-directory)
                          "vellum://app/index.html"
                          (vellum--channel))
    (vellum--send view "theme" (vellum--colours))
    (vellum--send view "dark" (vellum--dark-colours))
    (vellum--send view "setUser" (or user-full-name ""))
    (when vellum--trim (vellum--send view "trim" t))
    (when vellum--thumbs (vellum--send view "thumbnails" t))
    (unless (eq vellum--spread 'none) (vellum--send view "spreads" vellum--spread))
    (vellum--load view place)
    view))

(defun vellum--load (view &optional place)
  "Show the current buffer's file in VIEW, at PLACE or where it is.
The view may read that file and no other."
  (vellum-module-allow (vellum--view-id view) buffer-file-name)
  (vellum--send view "load" buffer-file-name place))

(defun vellum--destroy-view (view)
  (vellum-module-destroy (vellum--view-id view))
  (remhash (vellum--view-id view) vellum--views))


;;; Keeping the views over their windows

(defun vellum--windows (buffer)
  "The windows showing BUFFER in graphic frames, the selected one first."
  (let ((windows (cl-remove-if-not
                  (lambda (window) (display-graphic-p (window-frame window)))
                  (get-buffer-window-list buffer 'nomini 'visible))))
    (if (memq (selected-window) windows)
        (cons (selected-window) (delq (selected-window) windows))
      windows)))

(defun vellum--place-view (view)
  "Lay VIEW over its window."
  (pcase-let* ((window (vellum--view-window view))
               (`(,fl ,ft ,fr ,fb) (frame-edges (window-frame window) 'outer-edges))
               (`(,l ,top ,r ,b) (window-body-pixel-edges window)))
    (unless (vellum-module-place (vellum--view-id view) fl ft (- fr fl) (- fb ft)
                                 l top (- r l) (- b top))
      (vellum-module-hide (vellum--view-id view)))))

(defun vellum--sync-buffer ()
  "Give each window showing the current buffer a view of its own."
  (let* ((windows (vellum--windows (current-buffer)))
         (views (vellum--buffer-views))
         (kept (cl-remove-if-not (lambda (view) (memq (vellum--view-window view) windows))
                                 views))
         (spare (cl-set-difference views kept)))
    ;; A window without a view takes one whose window has gone or shows
    ;; something else; failing that, a new one opens where the reader is.
    (dolist (window windows)
      (unless (cl-find window kept :key #'vellum--view-window)
        (let ((view (or (pop spare) (vellum--create-view window (vellum--initial-place)))))
          (setf (vellum--view-window view) window)
          (push view kept))))
    (if kept
        (mapc #'vellum--destroy-view spare)
      ;; Out of sight: one view waits, hidden, for the buffer to be shown again.
      (when spare
        (vellum--remember-place)
        (setf (vellum--view-window (car spare)) nil)
        (vellum-module-hide (vellum--view-id (car spare)))
        (mapc #'vellum--destroy-view (cdr spare))))
    (mapc #'vellum--place-view kept)))

(defun vellum--sync-views (&rest _)
  "Put a view over every window showing a PDF; hide or let go of the rest."
  (dolist (buffer vellum--buffers)
    (if (buffer-live-p buffer)
        (with-current-buffer buffer (vellum--sync-buffer))
      (setq vellum--buffers (delq buffer vellum--buffers))
      (mapc #'vellum--destroy-view (vellum--buffer-views buffer)))))

(defun vellum--watch-windows ()
  (if (null vellum--buffers)
      (progn
        (remove-hook 'window-state-change-hook #'vellum--sync-views)
        (remove-hook 'window-size-change-functions #'vellum--sync-views)
        (remove-hook 'enable-theme-functions #'vellum--retheme))
    (add-hook 'window-state-change-hook #'vellum--sync-views)
    (add-hook 'window-size-change-functions #'vellum--sync-views)
    (add-hook 'enable-theme-functions #'vellum--retheme)))


;;; Paper

(defun vellum--blend (a b f)
  "The colour F of the way from colour A to colour B."
  (apply #'format "#%02x%02x%02x"
         (cl-mapcar (lambda (x y) (round (* 255 (+ x (* f (- y x))))))
                    (color-name-to-rgb a) (color-name-to-rgb b))))

(defun vellum--colours ()
  "The page's colours, taken from the faces Emacs is drawing with."
  (let* ((paper (face-background 'default nil t))
         (ink (face-foreground 'default nil t))
         (faded (or (face-foreground 'shadow nil t) ink))
         (rgb (mapcar (lambda (c) (round (* 255 c))) (color-name-to-rgb ink))))
    `((paper . ,(vellum--blend paper paper 0))
      (ink . ,(vellum--blend ink ink 0))
      (faded . ,(vellum--blend faded faded 0))
      (rule . ,(vellum--blend paper ink 0.1))
      (mark . ,(format "rgba(%d,%d,%d,0.14)" (nth 0 rgb) (nth 1 rgb) (nth 2 rgb)))
      (caret . ,(vellum--blend (or (face-background 'cursor nil t) ink)
                               (or (face-background 'cursor nil t) ink) 0))
      (region . ,(let ((region (face-background 'region nil t)))
                   (if (and region (color-defined-p region)) (vellum--blend region region 0)
                     "#b4d5fe"))))))

(defun vellum--retheme (&rest _)
  (dolist (buffer vellum--buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (vellum--js-all "theme" (vellum--colours))
        (vellum--js-all "dark" (vellum--dark-colours))))))

(defun vellum--dark-theme-p ()
  (let ((paper (face-background 'default nil t)))
    (and paper (color-defined-p paper) (color-dark-p (color-name-to-rgb paper)))))

(defun vellum--dark-p ()
  (if (eq vellum--dark 'auto) (vellum--dark-theme-p) vellum--dark))

(defun vellum--dark-colours ()
  "The colours white and black turn on a dark page; nil if pages are printed.
They are the theme's, if it is dark; under a light theme, two greys."
  (when (vellum--dark-p)
    (if (vellum--dark-theme-p)
        (let ((colours (vellum--colours)))
          `((paper . ,(alist-get 'paper colours)) (ink . ,(alist-get 'ink colours))))
      '((paper . "#1f1f1f") (ink . "#d4d4d4")))))


;;; Remembering places

(defvar vellum--places nil
  "Hash table of file to the place last read in it, once loaded.")

(defun vellum--places ()
  (or vellum--places
      (setq vellum--places
            (or (ignore-errors
                  (with-temp-buffer
                    (insert-file-contents vellum-places-file)
                    (let ((table (make-hash-table :test #'equal)))
                      (pcase-dolist (`(,file . ,place) (read (current-buffer)))
                        (puthash file place table))
                      table)))
                (make-hash-table :test #'equal)))))

(defun vellum--remember-place ()
  (when-let* ((place (and buffer-file-name (vellum--place))))
    (puthash buffer-file-name place (vellum--places))))

(defun vellum--save-places ()
  (dolist (buffer vellum--buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (vellum--remember-place))))
  (when vellum--places
    (let (alist)
      (maphash (lambda (file place)
                 (when (file-exists-p file) (push (cons file place) alist)))
               vellum--places)
      (with-temp-file vellum-places-file
        (let ((print-length nil) (print-level nil))
          (prin1 alist (current-buffer)))))))


;;; Messages from the viewer

(defun vellum--receive (view type message)
  "Act on MESSAGE, of TYPE, from VIEW of the current buffer."
  (let-alist message
    (pcase type
      ('ready
       (setf (vellum--view-ready view) t)
       (let ((queue (vellum--view-queue view)))
         (setf (vellum--view-queue view) nil)
         (dolist (script queue)
           (vellum-module-eval (vellum--view-id view) script))))
      ('loaded
       (setf (vellum--view-loaded view) t)
       (setq vellum--retries 0
             vellum--text nil
             vellum--caret-stale vellum-caret-mode
             vellum--title (and .title (not (string-empty-p .title)) .title))
       (let ((pending (vellum--view-after-load view)))
         (setf (vellum--view-after-load view) nil)
         (mapc #'funcall pending))
       ;; Every view reloads the file; the buffer's own business is done once.
       (when (eq view (vellum--view))
         (vellum--send view "outline")
         ;; The text in the buffer is the old file's: ask for the new.
         (when vellum-caret-mode (vellum--send view "pageTexts"))
         (run-hooks 'vellum-after-load-hook)))
      ('place
       (setf (vellum--view-place view) message)
       (force-mode-line-update t))
      ('failed
       ;; Most often the compiler is still writing the file: look again.
       (when (< vellum--retries 8)
         (cl-incf vellum--retries)
         (vellum--reload-soon 0.4)))
      ('focus
       (let ((window (vellum--view-window view)))
         (when (and (window-live-p window) (not (eq window (selected-window)))
                    (not (minibuffer-window-active-p (minibuffer-window))))
           (select-window window))))
      ('inverse (vellum--inverse-search .page .x .y .word))
      ('link
       ;; The module passes on only web and mail addresses; be sure of it.
       (when (stringp .url) (vellum--open-url .url)))
      ('hints (setq vellum--hints (or .links 'none)))
      ('unsaved
       (setq vellum--unsaved (or .count 0))
       (set-buffer-modified-p (> vellum--unsaved 0))
       (vellum--annotations-refresh-soon))
      ('annotations (vellum--annotations-show .items))
      ('saved (setq vellum--saved-bytes (or .data (list 'error .error))))
      ('text
       (setq vellum--text (vconcat .pages))
       (when vellum-caret-mode (vellum--caret-fill)))
      ('caret
       ;; A click in the PDF puts the caret there, in caret mode or not.
       (when (and .click (not vellum-caret-mode) vellum-click-places-caret)
         (let ((vellum--caret-placed t)) (vellum-caret-mode 1)))
       ;; Where the caret starts counts only if it has not moved since.
       (when (and vellum-caret-mode
                  (not (and .start (not (eql (point) vellum--caret-start)))))
         (let ((pos (vellum--caret-position .pos)))
           (cond (.mark (push-mark (vellum--caret-position .mark) t t))
                 ((not .start) (deactivate-mark)))
           (goto-char pos)
           (when-let* ((window (vellum--view-window view)))
             (when (window-live-p window) (set-window-point window pos)))
           (vellum--caret-update))))
      ('history
       (message (if (equal .empty "back") "No earlier place" "No later place")))
      ('outline
       (setq vellum--outline .items
             imenu--index-alist nil))
      ('selection
       (if (string-empty-p .text)
           (message "Nothing is selected in the PDF")
         (kill-new .text)
         (message "Copied: %s" (truncate-string-to-width
                                (string-replace "\n" " " .text) 60 nil nil t))))
      ('find
       (pcase .state
         ("missing" (message "No match for \"%s\"" vellum--query))
         ((or "found" "wrapped" "count")
          (when (and .total (> .total 0))
            (message "\"%s\": %d of %d%s" vellum--query .current .total
                     (if (equal .state "wrapped") " (wrapped)" ""))))))
      ('crashed
       (message "Vellum: the viewer stopped; reopening %s" (buffer-name))
       (let ((window (vellum--view-window view))
             (place (or (vellum--place view) (vellum--initial-place))))
         (vellum--destroy-view view)
         (vellum--create-view window place)
         (vellum--sync-views)))
      ('error (message "Vellum: %s %s" .message (or .detail ""))))))


;;; The mode

(defun vellum--start ()
  "Show the current buffer's file, in a view for each window showing it."
  (vellum--ensure-module)
  (mapc #'vellum--destroy-view (vellum--buffer-views))
  (cl-pushnew (current-buffer) vellum--buffers)
  ;; The file starts loading now, out of sight; the first window to show
  ;; the buffer takes this view.
  (vellum--create-view nil (vellum--initial-place))
  (vellum--watch-windows)
  (vellum--sync-views))

(defun vellum--stop ()
  (when (memq (current-buffer) vellum--buffers)
    (vellum--remember-place)
    (when vellum--watch (file-notify-rm-watch vellum--watch))
    (when vellum--reload-timer (cancel-timer vellum--reload-timer))
    (mapc #'vellum--destroy-view (vellum--buffer-views))
    (setq vellum--buffers (delq (current-buffer) vellum--buffers)
          vellum--watch nil
          vellum--reload-timer nil)
    (vellum--watch-windows)))

(defun vellum--reload-soon (&optional delay)
  "Show the file again once it has stopped changing."
  (when vellum--reload-timer (cancel-timer vellum--reload-timer))
  (setq vellum--reload-timer
        (run-with-timer (or delay 0.1) nil
                        (lambda (buffer)
                          (when (buffer-live-p buffer)
                            (with-current-buffer buffer
                              (setq vellum--reload-timer nil)
                              (when (and (memq buffer vellum--buffers)
                                         (file-exists-p buffer-file-name))
                                (set-visited-file-modtime)
                                (dolist (view (vellum--buffer-views))
                                  (vellum--load view))))))
                        (current-buffer))))

(defun vellum--watch-file ()
  "Reload when the compiler writes the PDF again."
  (let ((buffer (current-buffer))
        (name (file-name-nondirectory buffer-file-name)))
    (setq vellum--watch
          (ignore-errors
            (file-notify-add-watch
             (file-name-directory buffer-file-name) '(change)
             (lambda (event)
               (pcase-let ((`(,_ ,action ,file . ,rest) event))
                 (when (and (buffer-live-p buffer)
                            (memq action '(created changed renamed))
                            (member name (mapcar #'file-name-nondirectory
                                                 (cons file (delq nil rest)))))
                   (with-current-buffer buffer
                     (setq vellum--retries 0)
                     (vellum--reload-soon))))))))))

(defun vellum-revert (&rest _)
  "Show the PDF as it now is on disk, keeping the place."
  (interactive)
  (setq vellum--retries 0)
  (vellum--reload-soon 0))

(defun vellum--mode-line ()
  ;; A mode line is drawn with its own window selected, so this is the
  ;; place of the view in that window.
  (if-let* ((view (vellum--view))
            (place (vellum--view-place view)))
      (let-alist place
        (format "%d/%d  %d%%%%" .current .pages (round (* 100 (or .zoom 1)))))
    ""))

(defun vellum-position ()
  "Where the reader is, for a mode or header line: page, pages, zoom."
  (vellum--mode-line))

(defvar-keymap vellum-mode-map
  :doc "Keys for reading a PDF."
  "<remap> <next-line>" #'vellum-scroll-down-line
  "<remap> <previous-line>" #'vellum-scroll-up-line
  "<remap> <scroll-up-command>" #'vellum-scroll-down
  "<remap> <scroll-down-command>" #'vellum-scroll-up
  "<remap> <forward-char>" #'vellum-scroll-right
  "<remap> <backward-char>" #'vellum-scroll-left
  "<remap> <beginning-of-buffer>" #'vellum-first-page
  "<remap> <end-of-buffer>" #'vellum-last-page
  "<remap> <goto-line>" #'vellum-goto-page
  "<remap> <consult-goto-line>" #'vellum-goto-page
  "<remap> <kill-ring-save>" #'vellum-copy
  "<remap> <copy-region-as-kill>" #'vellum-copy
  "<remap> <ns-copy-including-secondary>" #'vellum-copy
  "<remap> <kill-region>" #'vellum-copy
  "<remap> <isearch-forward>" #'vellum-search
  "<remap> <isearch-backward>" #'vellum-search-backward
  "<remap> <keyboard-quit>" #'vellum-quit
  "<remap> <revert-buffer>" #'vellum-revert
  "<remap> <point-to-register>" #'vellum-place-to-register
  "<remap> <occur>" #'vellum-occur
  "m" #'vellum-place-to-register
  "'" #'jump-to-register
  "SPC" #'vellum-scroll-down
  "S-SPC" #'vellum-scroll-up
  "DEL" #'vellum-scroll-up
  "j" #'vellum-scroll-down-line
  "k" #'vellum-scroll-up-line
  "d" #'vellum-scroll-down-half
  "u" #'vellum-scroll-up-half
  "n" #'vellum-next-page
  "p" #'vellum-previous-page
  "<" #'vellum-first-page
  ">" #'vellum-last-page
  "+" #'vellum-zoom-in
  "=" #'vellum-zoom-in
  "-" #'vellum-zoom-out
  "0" #'vellum-fit-width
  "w" #'vellum-fit-width
  "f" #'vellum-fit-page
  "1" #'vellum-actual-size
  "c" #'vellum-trim-margins
  "2" #'vellum-two-pages
  "t" #'vellum-thumbnails
  "i" #'vellum-dark-pages
  "v" #'vellum-caret-mode
  "A" #'vellum-annotations
  "C-c C-a h" #'vellum-highlight
  "C-c C-a a" #'vellum-annotate
  "C-c C-a l" #'vellum-annotations
  "s" #'vellum-search
  "r" #'vellum-search-backward
  "o" #'imenu
  "F" #'vellum-follow-link
  "l" #'vellum-back
  "B" #'vellum-back
  "N" #'vellum-forward
  "<remap> <xref-go-back>" #'vellum-back
  "<remap> <xref-go-forward>" #'vellum-forward
  "g" #'vellum-revert)

;;;###autoload
(define-derived-mode vellum-mode special-mode "PDF"
  "Read a PDF in a native view laid over this window.

The view scrolls and zooms by trackpad.  A click on a link follows it:
within the PDF it jumps, and \\[vellum-back] goes back; a web address
opens with `browse-url'.  A double click, or a click with the command
key held, goes to the TeX source of that spot.

\\{vellum-mode-map}"
  :interactive nil
  (unless buffer-file-name
    (user-error "Vellum shows PDF files; this buffer has none"))
  ;; The file's bytes are of no use as text: the view reads the file itself.
  (let ((inhibit-read-only t))
    (erase-buffer))
  (set-buffer-modified-p nil)
  (setq buffer-undo-list t
        buffer-read-only t
        cursor-type nil
        truncate-lines t
        mode-line-position '((:eval (vellum--mode-line))))
  ;; The buffer's text, when it has any, is the caret's copy of the PDF's:
  ;; nothing to auto-save, or to lock the file for.
  (auto-save-mode -1)
  (setq-local create-lockfiles nil)
  (setq-local revert-buffer-function #'vellum-revert
              buffer-stale-function (lambda (&rest _) nil)
              left-margin-width 0
              right-margin-width 0
              imenu-create-index-function #'vellum--imenu-index
              imenu-default-goto-function #'vellum--imenu-goto
              imenu-auto-rescan t
              bookmark-make-record-function #'vellum-bookmark-make-record)
  (setq vellum--thumbs vellum-thumbnails
        vellum--trim vellum-trim-margins
        vellum--dark vellum-dark-pages
        vellum--spread vellum-spread)
  (add-hook 'kill-buffer-hook #'vellum--stop nil t)
  (add-hook 'change-major-mode-hook #'vellum--stop nil t)
  ;; Saving writes the PDF with its annotations, never the buffer's text.
  (add-hook 'write-contents-functions #'vellum--write nil t)
  (add-hook 'kill-emacs-hook #'vellum--save-places)
  (vellum--start)
  (vellum--watch-file))


;;; Commands

(defun vellum-scroll-down-line (&optional n)
  "Move N lines further into the PDF."
  (interactive "p")
  (vellum--js "scroll" "line" (or n 1)))

(defun vellum-scroll-up-line (&optional n)
  "Move N lines back in the PDF."
  (interactive "p")
  (vellum--js "scroll" "line" (- (or n 1))))

(defun vellum-scroll-down (&optional _)
  "Move a screen further into the PDF."
  (interactive)
  (vellum--js "scroll" "screen" 1))

(defun vellum-scroll-up (&optional _)
  "Move a screen back in the PDF."
  (interactive)
  (vellum--js "scroll" "screen" -1))

(defun vellum-scroll-down-half ()
  "Move half a screen further into the PDF."
  (interactive)
  (vellum--js "scroll" "half" 1))

(defun vellum-scroll-up-half ()
  "Move half a screen back in the PDF."
  (interactive)
  (vellum--js "scroll" "half" -1))

(defun vellum-scroll-right (&optional n)
  "Move the view N steps to the right."
  (interactive "p")
  (vellum--js "scroll" "right" (or n 1)))

(defun vellum-scroll-left (&optional n)
  "Move the view N steps to the left."
  (interactive "p")
  (vellum--js "scroll" "left" (or n 1)))

(defun vellum-next-page (&optional n)
  "Go N pages forward."
  (interactive "p")
  (vellum--js "page" (or n 1) t))

(defun vellum-previous-page (&optional n)
  "Go N pages back."
  (interactive "p")
  (vellum--js "page" (- (or n 1)) t))

(defun vellum-first-page ()
  "Go to the start of the PDF."
  (interactive)
  (vellum--js "edge" "start"))

(defun vellum-last-page ()
  "Go to the end of the PDF."
  (interactive)
  (vellum--js "edge" "end"))

(defun vellum-goto-page (page)
  "Go to PAGE."
  (interactive
   (list (or (and current-prefix-arg (prefix-numeric-value current-prefix-arg))
             (read-number (format "Page (1-%s): "
                                  (or (alist-get 'pages (vellum--view-place (vellum--view))) "?"))))))
  (vellum--js "page" page))

(defun vellum-back ()
  "Go back to where the last jump left: a link, a page by number, an end."
  (interactive)
  (vellum--js "history" -1))

(defun vellum-forward ()
  "Go forward again to where `vellum-back' left."
  (interactive)
  (vellum--js "history" 1))

(defun vellum--open-url (url)
  "Open URL with `browse-url', if it is a web or mail address."
  (if (let ((case-fold-search t))
        (string-match-p "\\`\\(?:https?\\|mailto\\):" url))
      (browse-url url)
    (message "Vellum: not following %s" url)))

(defun vellum-follow-link ()
  "Follow a link in view, chosen by the label drawn over it."
  (interactive)
  (let ((view (vellum--view)))
    (unless view (user-error "No view"))
    (setq vellum--hints nil)
    (vellum--send view "hints" vellum-hint-characters)
    (with-timeout (2 (user-error "The viewer did not answer"))
      (while (not vellum--hints)
        (accept-process-output (vellum--channel) 0.05)))
    (unwind-protect
        (let ((links (if (eq vellum--hints 'none) nil vellum--hints))
              (typed ""))
          (unless links (user-error "No links in view"))
          (while (let ((matches (cl-remove-if-not
                                 (lambda (link) (string-prefix-p typed (alist-get 'label link)))
                                 links)))
                   (cond
                    ((null matches) (setq typed (substring typed 0 -1)) t)
                    ((and (null (cdr matches))
                          (equal typed (alist-get 'label (car matches))))
                     (let ((url (alist-get 'url (car matches))))
                       (vellum--send view "hintFollow" typed)
                       (setq links nil)
                       (when url (vellum--open-url url)))
                     nil)
                    (t t)))
            (vellum--send view "hintsFilter" typed)
            (let ((key (read-key (format "Link: %s" typed))))
              (cond ((memq key '(?\C-g escape ?\C-\[)) (keyboard-quit))
                    ((memq key '(?\d backspace))
                     (setq typed (if (string-empty-p typed) typed (substring typed 0 -1))))
                    ((and (characterp key) (seq-contains-p vellum-hint-characters key))
                     (setq typed (concat typed (string key))))))))
      (vellum--send view "hintsClear"))))

(defun vellum-zoom-in () "Enlarge the PDF." (interactive) (vellum--js "zoom" "in"))
(defun vellum-zoom-out () "Shrink the PDF." (interactive) (vellum--js "zoom" "out"))
(defun vellum-fit-width () "Fit pages to the window's width." (interactive)
       (vellum--js "zoom" "page-width"))
(defun vellum-fit-page () "Fit a whole page in the window." (interactive)
       (vellum--js "zoom" "page-fit"))
(defun vellum-actual-size () "Show the PDF at its printed size." (interactive)
       (vellum--js "zoom" "1"))

(defun vellum-trim-margins (&optional arg)
  "Trim the margins away, so the text fills the window; or show them again.
With ARG, trim if it is positive, else show them."
  (interactive (list (or current-prefix-arg 'toggle)))
  (setq vellum--trim (if (eq arg 'toggle) (not vellum--trim)
                       (> (prefix-numeric-value arg) 0)))
  (vellum--js-all "trim" vellum--trim)
  (message (if vellum--trim "Margins trimmed" "Margins shown")))

(defun vellum-dark-pages (&optional arg)
  "Show the pages dark, in the theme's colours; or as printed again.
With ARG, show them dark if it is positive."
  (interactive (list (or current-prefix-arg 'toggle)))
  (setq vellum--dark (if (eq arg 'toggle) (not (vellum--dark-p))
                       (> (prefix-numeric-value arg) 0)))
  (vellum--js-all "dark" (vellum--dark-colours))
  (message (if vellum--dark "Pages dark" "Pages as printed")))

(defun vellum-thumbnails (&optional arg)
  "Show the pages small in a column beside the document, or put it away.
A click on one goes to it.  With ARG, show them if it is positive."
  (interactive (list (or current-prefix-arg 'toggle)))
  (setq vellum--thumbs (if (eq arg 'toggle) (not vellum--thumbs)
                         (> (prefix-numeric-value arg) 0)))
  (vellum--js-all "thumbnails" vellum--thumbs))

(defun vellum-two-pages (&optional book)
  "Show pages two side by side, or one to a row again.
With a prefix argument BOOK, the first page stands alone and the rest
are paired as a book opens."
  (interactive "P")
  (setq vellum--spread (cond (book 'even)
                             ((eq vellum--spread 'none) 'odd)
                             (t 'none)))
  (vellum--js-all "spreads" vellum--spread)
  (message (pcase vellum--spread
             ('none "One page to a row")
             ('odd "Two pages side by side")
             ('even "Two pages side by side, as a book"))))

(defun vellum-copy ()
  "Copy the text selected in the PDF."
  (interactive)
  (vellum--js "selection"))

(defun vellum-search (&optional backward)
  "Search the PDF.  Repeat to go to the next match; BACKWARD for the last.
An empty answer searches again for the previous query."
  (interactive)
  (let ((query (if (and vellum--query
                        (memq last-command '(vellum-search vellum-search-backward)))
                   vellum--query
                 (read-string (if vellum--query
                                  (format "Search PDF (default %s): " vellum--query)
                                "Search PDF: ")
                              nil 'vellum-search-history vellum--query))))
    (unless (string-empty-p (or query ""))
      (setq vellum--query query)
      (vellum--js "find" query (and backward t)))))

(defun vellum-search-backward ()
  "Search the PDF backward."
  (interactive)
  (vellum-search t))

(defun vellum-quit ()
  "Clear the search highlights."
  (interactive)
  (vellum--js "findClose")
  (setq this-command 'keyboard-quit)
  (message "Quit"))

(defun vellum--imenu-index ()
  (cl-loop for item in vellum--outline
           collect (cons (concat (make-string (* 2 (alist-get 'depth item)) ?\s)
                                 (alist-get 'title item)
                                 (if-let* ((page (alist-get 'page item)))
                                     (format "  %d" page)
                                   ""))
                         (or (alist-get 'page item) 1))))

(defun vellum--imenu-goto (_name page &rest _)
  (vellum--js "page" page))


;;; Occur

(defun vellum--wait-for (variable what &optional seconds)
  "Wait for the viewer to set the buffer-local VARIABLE; WHAT names it."
  (with-timeout ((or seconds 2) (user-error "The viewer did not send %s" what))
    (while (not (symbol-value variable))
      (accept-process-output (vellum--channel) 0.05))))

(defun vellum--page-texts ()
  "The text of each page of the current buffer's PDF, as a vector."
  (unless vellum--text
    (let ((view (vellum--view)))
      (unless (and view (vellum--view-loaded view)) (user-error "The PDF is not shown yet"))
      (vellum--send view "pageTexts")
      (vellum--wait-for 'vellum--text "the text" 60)))
  vellum--text)

(defvar-local vellum--occur-source nil
  "The PDF buffer an occur buffer lists matches in.")
(defvar-local vellum--occur-regexp nil)

(defun vellum--occur-lines (pages regexp fold)
  "The lines of PAGES (a vector of strings) with matches for REGEXP.
Each is (PAGE LINE MATCHES), MATCHES being (FROM TO START END): where
the match is in LINE, and in its page's text.  FOLD folds case."
  (let (lines)
    (with-temp-buffer
      (dotimes (i (length pages))
        (erase-buffer)
        (insert (aref pages i))
        (goto-char (point-min))
        (let ((case-fold-search fold)
              (line nil))                 ; (BOL PAGE TEXT MATCHES) being gathered
          (while (and (not (eobp)) (re-search-forward regexp nil t))
            (let* ((start (match-beginning 0))
                   (end (match-end 0))
                   (bol (save-excursion (goto-char start) (line-beginning-position)))
                   (eol (save-excursion (goto-char start) (line-end-position))))
              (if (= start end)
                  (forward-char 1)        ; an empty match lists nothing
                (unless (eql (car line) bol)
                  (when line (push line lines))
                  (setq line (list bol (1+ i) (buffer-substring-no-properties bol eol) nil)))
                (push (list (- start bol) (- (min end eol) bol) (1- start) (1- end))
                      (nth 3 line)))))
          (when line (push line lines)))))
    (mapcar (lambda (line) (list (nth 1 line) (nth 2 line) (reverse (nth 3 line))))
            (nreverse lines))))

(defun vellum-occur (regexp)
  "List the lines of the PDF that match REGEXP.
As in isearch, an upper-case letter makes the search case-sensitive."
  (interactive (list (read-regexp "List lines matching" 'regexp-history-last)))
  (let* ((source (current-buffer))
         (lines (vellum--occur-lines (vellum--page-texts) regexp
                                     (isearch-no-upper-case-p regexp t)))
         (count (apply #'+ (mapcar (lambda (line) (length (nth 2 line))) lines))))
    (if (null lines)
        (message "No match for \"%s\"" regexp)
      (with-current-buffer (get-buffer-create (format "*Vellum occur: %s*" (buffer-name)))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (vellum-occur-mode)
          (setq vellum--occur-source source
                vellum--occur-regexp regexp
                next-error-last-buffer (current-buffer))
          (insert (format "%d match%s for \"%s\" in %s\n" count (if (= count 1) "" "es")
                          regexp (buffer-name source)))
          (pcase-dolist (`(,page ,text ,matches) lines)
            (let ((prefix (format "%5d: " page))
                  (first (cl-destructuring-bind (_ _ start end) (car matches)
                           (list page start end))))
              (setq text (copy-sequence text))
              (pcase-dolist (`(,from ,to ,start ,end) matches)
                (add-text-properties from to `(face match vellum-occur ,(list page start end))
                                     text))
              (insert (propertize (concat (propertize prefix 'face 'shadow) text)
                                  'vellum-line first 'vellum-indent (length prefix)
                                  'mouse-face 'highlight 'follow-link t)
                      "\n")))
          (goto-char (point-min))
          (forward-line 1)
          (forward-char (get-text-property (point) 'vellum-indent)))
        (display-buffer (current-buffer) '(nil (inhibit-same-window . t)))))))

(defun vellum--occur-at (&optional pos)
  "The (PAGE START END) of the match at POS, or of its line's first."
  (let ((pos (or pos (point))))
    (or (get-text-property pos 'vellum-occur)
        (get-text-property pos 'vellum-line))))

(defun vellum-occur-show (&optional pos)
  "Show in the PDF the match at POS, without leaving this buffer."
  (interactive)
  (pcase (vellum--occur-at pos)
    (`(,page ,start ,end)
     (let ((source vellum--occur-source))
       (unless (buffer-live-p source) (user-error "The PDF's buffer is gone"))
       (unless (get-buffer-window source 'visible)
         (display-buffer source '(nil (inhibit-same-window . t))))
       (with-current-buffer source
         (vellum--sync-views)
         (with-selected-window (get-buffer-window source 'visible)
           (vellum--js "mark" page start end)))))
    (_ (user-error "No match here"))))

(defun vellum-occur-goto (&optional event)
  "Go to the match at point (or clicked) in the PDF."
  (interactive (list last-nonmenu-event))
  (let ((pos (if (mouse-event-p event) (posn-point (event-start event)) (point))))
    (vellum-occur-show pos)
    (pop-to-buffer vellum--occur-source)))

(defun vellum-occur-next (&optional n)
  "Move to the Nth next line of matches and show it."
  (interactive "p")
  (vellum--occur-move (or n 1))
  (vellum-occur-show))

(defun vellum-occur-previous (&optional n)
  "Move to the Nth previous line of matches and show it."
  (interactive "p")
  (vellum--occur-move (- (or n 1)))
  (vellum-occur-show))

(defun vellum--occur-move (n)
  (let ((step (if (< n 0) -1 1)))
    (dotimes (_ (abs n))
      (let ((start (point)))
        (forward-line step)
        (while (and (not (get-text-property (point) 'vellum-line))
                    (zerop (forward-line step))))
        (unless (get-text-property (point) 'vellum-line)
          (goto-char start)
          (user-error "No more matches"))))
    (goto-char (+ (line-beginning-position)
                  (get-text-property (point) 'vellum-indent)))))

(defun vellum--occur-next-error (n &optional reset)
  (when reset (goto-char (point-min)))
  (vellum--occur-move n)
  (when-let* ((window (get-buffer-window (current-buffer))))
    (set-window-point window (point)))
  (vellum-occur-show))

(defun vellum-occur-rerun ()
  "Search the PDF again, as it now is."
  (interactive)
  (let ((regexp vellum--occur-regexp))
    (with-current-buffer vellum--occur-source
      (vellum-occur regexp))))

(defvar-keymap vellum-occur-mode-map
  :doc "Keys for the list of matches in a PDF."
  "RET" #'vellum-occur-goto
  "<mouse-2>" #'vellum-occur-goto
  "C-o" #'vellum-occur-show
  "n" #'vellum-occur-next
  "p" #'vellum-occur-previous
  "g" #'vellum-occur-rerun)

(define-derived-mode vellum-occur-mode special-mode "Vellum-Occur"
  "The lines of a PDF that match a regexp.
\\{vellum-occur-mode-map}"
  :interactive nil
  (setq-local next-error-function #'vellum--occur-next-error)
  (setq truncate-lines t))


;;; The caret

;; Caret mode puts the document's text in the PDF's buffer, out of sight
;; under the view, and lets point move in it as in any buffer: every motion
;; Emacs has moves the caret, and the region is the selection.  After each
;; command the viewer is told where point and mark are, as a page and a
;; count of characters into the text of that page.

(defvar-local vellum--page-starts nil
  "Where in the buffer each page's text starts, in caret mode: a vector.")
(defvar-local vellum--caret-sent nil)

(defun vellum--caret-spot (pos)
  "Where POS is in the document: an alist of page and offset."
  (let* ((starts vellum--page-starts)
         (lo 0) (hi (1- (length starts))))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi 1) 2)))
        (if (<= (aref starts mid) pos) (setq lo mid) (setq hi (1- mid)))))
    (let* ((start (aref starts lo))
           (next (and (< (1+ lo) (length starts)) (aref starts (1+ lo))))
           (end (if next (- next 3) (point-max))))
      ;; Past the page's last newline, at the form feed or after it (where
      ;; C-x [ and C-x ] stop), is the start of the next page.
      (if (and next (> pos end))
          `((page . ,(+ 2 lo)) (offset . 0))
        `((page . ,(1+ lo)) (offset . ,(- (min pos (max start end)) start)))))))

(defun vellum--caret-position (spot)
  "The buffer position at SPOT, an alist of page and offset."
  (let* ((starts vellum--page-starts)
         (page (min (max 1 (alist-get 'page spot 1)) (length starts)))
         (start (aref starts (1- page)))
         (end (if (< page (length starts)) (- (aref starts page) 3) (point-max))))
    (min (+ start (max 0 (alist-get 'offset spot 0))) (max start end))))

(defun vellum--caret-fill (&optional quiet)
  "Put the document's text in the buffer, keeping point's place in it.
QUIET, the view is not told: the caret is yet to be put somewhere."
  (let ((here (and vellum--page-starts (vellum--caret-spot (point))))
        (there (and vellum--page-starts (mark t) (vellum--caret-spot (mark t))))
        (active (region-active-p))
        (inhibit-read-only t)
        (pages (or vellum--text (vellum--page-texts)))
        starts)
    (erase-buffer)
    ;; Pages are parted by a form feed, so C-x ] and C-x [ go a page.
    (dotimes (i (length pages))
      (unless (zerop i) (insert "\n\f\n"))
      (push (point) starts)
      (insert (aref pages i)))
    (setq vellum--page-starts (vconcat (nreverse starts))
          vellum--caret-stale nil
          vellum--caret-sent nil)
    (set-buffer-modified-p (> vellum--unsaved 0))
    (when there (set-mark (vellum--caret-position there)))
    (unless active (deactivate-mark))
    (goto-char (if here (vellum--caret-position here) (point-min)))
    (unless quiet (vellum--caret-update))))

(defun vellum--caret-update ()
  "Tell the view in the selected window where point and the region are."
  (when (and vellum-caret-mode vellum--page-starts (not vellum--caret-stale))
    (let ((state (list (point) (and (region-active-p) (mark)) (selected-window))))
      (unless (equal state vellum--caret-sent)
        (setq vellum--caret-sent state)
        (vellum--js "caret" (vellum--caret-spot (point))
                    (and (region-active-p) (vellum--caret-spot (mark)))
                    (if vellum-caret-line t :json-false))))))

(defun vellum--prose (text)
  "TEXT as prose: lines joined, words broken at a line's end mended."
  (let* ((text (replace-regexp-in-string "\n\f\n" "\n" text))
         (text (replace-regexp-in-string "\\([[:alpha:]]\\)-\n\\([[:lower:]]\\)" "\\1\\2" text))
         (text (replace-regexp-in-string "[ \t]*\n[ \t]*" " " text)))
    (string-trim text)))

(defun vellum--region-text (&optional raw)
  "The region's text: as prose, or RAW, as the PDF breaks it."
  (unless (use-region-p) (user-error "No region"))
  (let ((text (buffer-substring-no-properties (region-beginning) (region-end))))
    (if raw text (vellum--prose text))))

(defun vellum-caret-copy (&optional raw)
  "Copy the region, its lines joined; with a prefix argument RAW, as it is."
  (interactive "P")
  (let ((text (vellum--region-text raw)))
    (kill-new text)
    (deactivate-mark)
    (message "Copied: %s" (truncate-string-to-width (string-replace "\n" " " text) 60 nil nil t))))

(defun vellum-send-to-kill-ring (beg end)
  "Copy the text from BEG to END, the default `vellum-send-function'."
  (kill-new (buffer-substring-no-properties beg end))
  (message "Copied, with where it is from"))

(defun vellum-send (&optional raw)
  "Send the region to `vellum-send-function', saying where it is from.
With a prefix argument RAW, its lines as the PDF breaks them."
  (interactive "P")
  (let* ((text (vellum--region-text raw))
         (where (format "%s, p. %d:" (or vellum--title (file-name-nondirectory buffer-file-name))
                        (alist-get 'page (vellum--caret-spot (region-beginning))))))
    (deactivate-mark)
    (with-temp-buffer
      (insert where "\n" text)
      (funcall vellum-send-function (point-min) (point-max)))))

(defvar-keymap vellum-caret-mode-map
  :doc "Keys for the caret: Emacs's own motions move it."
  "<remap> <next-line>" #'next-line
  "<remap> <previous-line>" #'previous-line
  "<remap> <forward-char>" #'forward-char
  "<remap> <backward-char>" #'backward-char
  "<remap> <beginning-of-buffer>" #'beginning-of-buffer
  "<remap> <end-of-buffer>" #'end-of-buffer
  "<remap> <isearch-forward>" #'isearch-forward
  "<remap> <isearch-backward>" #'isearch-backward
  "<remap> <keyboard-quit>" #'keyboard-quit
  "<remap> <kill-ring-save>" #'vellum-caret-copy
  "<remap> <copy-region-as-kill>" #'vellum-caret-copy
  "<remap> <ns-copy-including-secondary>" #'vellum-caret-copy
  "<remap> <kill-region>" #'vellum-caret-copy
  "S" #'vellum-send
  "h" #'vellum-highlight
  "a" #'vellum-annotate
  "v" #'vellum-caret-mode
  "A" #'vellum-annotations
  "C-c C-a h" #'vellum-highlight
  "C-c C-a a" #'vellum-annotate
  "C-c C-a l" #'vellum-annotations
  "<escape>" #'vellum-caret-mode)

(define-minor-mode vellum-caret-mode
  "Move a caret through the PDF's text with Emacs's own motions.
The document's text is in the buffer while this is on, and point is the
caret: \\[forward-word], \\[forward-sentence], \\[next-line], isearch and the rest move it,
\\[set-mark-command] starts a region, and the view shows both.  A click puts the caret
there; a stroke of the mouse makes the region.

\\<vellum-caret-mode-map>\\[vellum-caret-copy] copies the region as prose, its lines joined (with a
prefix argument, as the PDF breaks them); \\[vellum-send] sends it, saying where it
is from, to `vellum-send-function'.

\\{vellum-caret-mode-map}"
  :lighter " Caret"
  (unless (derived-mode-p 'vellum-mode)
    (setq vellum-caret-mode nil)
    (user-error "Caret mode is for a PDF in Vellum mode"))
  (if vellum-caret-mode
      (progn
        (setq cursor-type nil)
        (setq vellum--page-starts nil)
        ;; The text is prose: sentences end at one space, and expand-region
        ;; (if there is one) grows by words, brackets, sentences and pages.
        (setq-local sentence-end-double-space nil)
        (when (require 'text-mode-expansions nil t)
          (setq-local er/try-expand-list
                      '(er/mark-word er/mark-symbol er/mark-inside-quotes er/mark-outside-quotes
                        er/mark-inside-pairs er/mark-outside-pairs er/mark-url er/mark-email
                        er/mark-text-sentence er/mark-text-paragraph mark-page)))
        (vellum--caret-fill t)
        (add-hook 'post-command-hook #'vellum--caret-update nil t)
        (setq vellum--caret-start (point))
        (unless vellum--caret-placed (vellum--js "caretStart")))
    (remove-hook 'post-command-hook #'vellum--caret-update t)
    (vellum--js-all "caret" nil)
    (let ((inhibit-read-only t)) (erase-buffer))
    (set-buffer-modified-p (> vellum--unsaved 0))
    (setq vellum--page-starts nil
          vellum--caret-sent nil)
    (deactivate-mark)))


;;; Highlights and notes

;; A highlight is made from the region in caret mode, and may carry a note.
;; It is drawn at once and written into the PDF when the buffer is saved
;; (C-x C-s), as any reader of PDFs would show it; till then the buffer is
;; modified.  A PDF rewritten by its compiler keeps the highlights not yet
;; saved, but one saved is lost with the next build: they are for reading.

(defun vellum--colour-bytes (colour)
  (mapcar (lambda (c) (round (* 255 c))) (color-name-to-rgb colour)))

(defun vellum-highlight (&optional note)
  "Highlight the region in the PDF; with NOTE, give it that note."
  (interactive)
  (unless (and vellum-caret-mode (use-region-p))
    (user-error "Mark some text first: v for a caret, or a stroke of the mouse"))
  (vellum--js "highlight" (vellum--caret-spot (region-beginning))
              (vellum--caret-spot (region-end))
              (vellum--colour-bytes vellum-highlight-color)
              (and note (not (string-empty-p note)) note))
  (deactivate-mark))

(defun vellum-annotate (note)
  "Highlight the region in the PDF with a NOTE, read from the minibuffer."
  (interactive
   (progn (unless (and vellum-caret-mode (use-region-p))
            (user-error "Mark some text first: v for a caret, or a stroke of the mouse"))
          (list (read-string "Note: "))))
  (vellum-highlight note))

(defun vellum--write ()
  "Write the PDF with its annotations as they now are.
For `write-contents-functions'."
  (when (> vellum--unsaved 0)
    (let ((view (vellum--view)))
      (setq vellum--saved-bytes nil)
      (vellum--send view "saveBytes")
      (vellum--wait-for 'vellum--saved-bytes "the PDF" 120)
      (when (consp vellum--saved-bytes)
        (error "Vellum: the PDF could not be written: %s" (cadr vellum--saved-bytes)))
      (let ((bytes (base64-decode-string vellum--saved-bytes)))
        (setq vellum--saved-bytes nil)
        ;; A backup of the file as it was, the first time.
        (unless buffer-backed-up
          (let ((backup-by-copying t)) (ignore-errors (backup-buffer))))
        (let ((coding-system-for-write 'no-conversion)
              (write-region-inhibit-fsync nil))
          (write-region bytes nil buffer-file-name nil 'quiet))
        (setq vellum--unsaved 0)
        (set-visited-file-modtime)
        (message "Wrote %s" buffer-file-name))))
  ;; The buffer's own text is never written.
  t)

;; The list of annotations

(defvar-local vellum--annotations-source nil)

(defun vellum-annotations ()
  "List the PDF's highlights and notes."
  (interactive)
  (vellum--js "annotations"))

(defun vellum--annotations-buffer (&optional source)
  (get-buffer-create (format "*Vellum annotations: %s*" (buffer-name source))))

(defun vellum--annotations-refresh-soon ()
  "Bring the list of annotations up to date, if it is shown."
  (when (get-buffer-window (vellum--annotations-buffer) 'visible)
    (vellum--js "annotations")))

(defun vellum--annotations-show (items)
  (let ((source (current-buffer))
        (buffer (vellum--annotations-buffer)))
    (with-current-buffer buffer
      (vellum-annotations-mode)
      (setq vellum--annotations-source source
            tabulated-list-entries
            (mapcar (lambda (item)
                      (let-alist item
                        (list .id
                              (vector (format "%d" .page)
                                      (propertize (concat .kind (cond (.unsaved "*") (.removed " -") (t "")))
                                                  'face (cond (.removed 'shadow) (.unsaved 'warning) (t 'default)))
                                      (string-replace "\n" " " (or .text ""))
                                      (string-replace "\n" " " (or .note ""))))))
                    items))
      (tabulated-list-print t))
    (display-buffer buffer '(nil (inhibit-same-window . t)))))

(defun vellum--annotation-call (function &rest args)
  "Call the viewer's FUNCTION for the annotation at point, with ARGS."
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "No annotation here"))
    (with-current-buffer vellum--annotations-source
      (apply #'vellum--js function id args))))

(defun vellum-annotations-show ()
  "Show the annotation at point in the PDF."
  (interactive)
  (vellum--annotation-call "annotationShow"))

(defun vellum-annotations-goto ()
  "Show the annotation at point in the PDF, and go there."
  (interactive)
  (vellum-annotations-show)
  (pop-to-buffer vellum--annotations-source))

(defun vellum-annotations-remove ()
  "Take away the annotation at point (when the PDF is next saved)."
  (interactive)
  (vellum--annotation-call "annotationRemove"))

(defun vellum-annotations-edit ()
  "Give the highlight at point a new note."
  (interactive)
  (let ((entry (tabulated-list-get-entry)))
    (vellum--annotation-call "annotationNote"
                             (read-string "Note: " (and entry (aref entry 3))))))

(defun vellum-annotations-refresh ()
  "List the annotations again."
  (interactive)
  (with-current-buffer vellum--annotations-source (vellum--js "annotations")))

(defun vellum-annotations-save ()
  "Save the PDF with its annotations."
  (interactive)
  (with-current-buffer vellum--annotations-source (save-buffer)))

(defvar-keymap vellum-annotations-mode-map
  :doc "Keys for the list of a PDF's annotations."
  "RET" #'vellum-annotations-goto
  "C-o" #'vellum-annotations-show
  "SPC" #'vellum-annotations-show
  "d" #'vellum-annotations-remove
  "k" #'vellum-annotations-remove
  "e" #'vellum-annotations-edit
  "g" #'vellum-annotations-refresh
  "C-x C-s" #'vellum-annotations-save)

(define-derived-mode vellum-annotations-mode tabulated-list-mode "Vellum-Annotations"
  "The highlights and notes of a PDF.
A star marks one not yet saved into the file, a dash one to be taken
away when it is.  \\[vellum-annotations-save] saves the PDF.

\\{vellum-annotations-mode-map}"
  :interactive nil
  (setq tabulated-list-format [("Page" 5 (lambda (a b) (< (string-to-number (aref (cadr a) 0))
                                                           (string-to-number (aref (cadr b) 0))))
                                 :right-align t)
                               ("Kind" 11 t) ("Text" 50 nil) ("Note" 0 nil)]
        tabulated-list-padding 1)
  (tabulated-list-init-header))


;;; Places to come back to: bookmarks, registers, Org links

(defun vellum--name-place (place)
  "A name for PLACE in the current buffer's PDF: its title and page."
  (format "%s, p. %d" (or vellum--title (file-name-nondirectory buffer-file-name))
          (alist-get 'page place 1)))

(defun vellum-goto-place (place)
  "Go to PLACE (an alist as `vellum--place' gives) in the current buffer.
The view that moves is the one in the selected window, once the buffer
has been put in a window; the place left can be gone back to."
  (setq vellum--pending-place place)
  (run-at-time 0 nil
               (lambda (buffer)
                 (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (vellum--sync-views)
                     (when-let* ((place vellum--pending-place)
                                 (view (vellum--view)))
                       (setq vellum--pending-place nil)
                       (if (vellum--view-loaded view)
                           (vellum--send view "jump" place)
                         (push (lambda () (vellum--send view "jump" place))
                               (vellum--view-after-load view)))))))
               (current-buffer)))

(defun vellum--visit (file place)
  "Make the current buffer FILE's, in Vellum mode, on its way to PLACE."
  (unless (file-exists-p file) (user-error "No such PDF: %s" file))
  (set-buffer (find-file-noselect file))
  (unless (derived-mode-p 'vellum-mode) (vellum-mode))
  (when place (vellum-goto-place place)))

;; Bookmarks

(defun vellum-bookmark-make-record ()
  "A bookmark of the place in this PDF."
  (let ((place (vellum--place)))
    `(,(vellum--name-place place)
      (filename . ,buffer-file-name)
      (vellum-place . ,place)
      (handler . vellum-bookmark-jump))))

(declare-function bookmark-get-filename "bookmark")
(declare-function bookmark-prop-get "bookmark")

;;;###autoload
(defun vellum-bookmark-jump (bookmark)
  "Go to the place in a PDF that BOOKMARK keeps."
  (vellum--visit (bookmark-get-filename bookmark)
                 (bookmark-prop-get bookmark 'vellum-place)))

;; Registers

(cl-defstruct (vellum--register (:constructor vellum--register-make) (:copier nil))
  file place name)

(defun vellum-place-to-register (register)
  "Keep the place in this PDF in REGISTER; `jump-to-register' comes back."
  (interactive (list (register-read-with-preview "Place to register: ")))
  (let ((place (vellum--place)))
    (unless place (user-error "The PDF is not shown yet"))
    (set-register register (vellum--register-make :file buffer-file-name :place place
                                                  :name (vellum--name-place place)))
    (message "%s in register %s" (vellum--name-place place)
             (single-key-description register))))

(cl-defmethod register-val-jump-to ((value vellum--register) _arg)
  (vellum--visit (vellum--register-file value) (vellum--register-place value))
  (switch-to-buffer (current-buffer)))

(cl-defmethod register-val-describe ((value vellum--register) _verbose)
  (princ (format "PDF: %s" (vellum--register-name value))))

;; Org links: vellum:FILE::PAGE++TOP, TOP being how far down the page.

(declare-function org-link-set-parameters "ol")
(declare-function org-link-store-props "ol")

(defun vellum-org-store-link (&optional _interactive)
  "Store a link to the place in this PDF, for `org-store-link'."
  (when (derived-mode-p 'vellum-mode)
    (let ((place (vellum--place)))
      (org-link-store-props
       :type "vellum"
       :link (format "vellum:%s::%d++%.3f" (abbreviate-file-name buffer-file-name)
                     (alist-get 'page place 1) (alist-get 'top place 0))
       :description (vellum--name-place place)))))

(defun vellum-org-follow (path &optional _arg)
  "Open the PDF place PATH, of the form FILE::PAGE++TOP."
  (let* ((parts (split-string path "::"))
         (spot (and (cdr parts) (split-string (cadr parts) "++")))
         (page (and spot (string-to-number (car spot))))
         (top (if (cdr spot) (string-to-number (cadr spot)) 0)))
    (vellum--visit (expand-file-name (car parts))
                   (and page (> page 0) `((page . ,page) (top . ,top) (left . 0))))
    (pop-to-buffer (current-buffer))))

(with-eval-after-load 'ol
  (org-link-set-parameters "vellum"
                           :follow #'vellum-org-follow
                           :store #'vellum-org-store-link))


;;; SyncTeX

(defun vellum--synctex (&rest args)
  "Run synctex with ARGS and return its output as an alist per record.
Each record starts at a Page or Input line."
  (with-temp-buffer
    (let ((status (apply #'call-process vellum-synctex-program nil t nil args))
          records record)
      (unless (eql status 0)
        (error "SyncTeX failed: %s" (string-trim (buffer-string))))
      (goto-char (point-min))
      (while (re-search-forward "^\\([A-Za-z]+\\):\\(.*\\)$" nil t)
        (let ((key (match-string 1))
              (value (match-string 2)))
          (when (member key '("Page" "Input"))
            (when record (push (nreverse record) records))
            (setq record nil))
          (when (or record (member key '("Page" "Input")))
            (push (cons key value) record))))
      (when record (push (nreverse record) records))
      (nreverse records))))

(defun vellum-synctex-forward (pdf source line &optional column)
  "Where LINE (and COLUMN) of SOURCE landed in PDF, as a list of boxes."
  (let ((default-directory (file-name-directory pdf)))
    (cl-loop for record in (vellum--synctex
                            "view" "-i" (format "%d:%d:%s" line (or column 0) source)
                            "-o" pdf)
             when (assoc "Page" record)
             collect (cl-flet ((n (key) (string-to-number
                                         (or (cdr (assoc key record)) "0"))))
                       `((page . ,(n "Page")) (h . ,(n "h")) (v . ,(n "v"))
                         (W . ,(n "W")) (H . ,(n "H")))))))

(defun vellum-synctex-inverse (pdf page x y)
  "The (FILE LINE COLUMN) that set the point X, Y on PAGE of PDF."
  (let* ((default-directory (file-name-directory pdf))
         (record (car (vellum--synctex
                       "edit" "-o" (format "%d:%.2f:%.2f:%s" page x y pdf)))))
    (when-let* ((input (cdr (assoc "Input" record))))
      (list (expand-file-name input)
            (string-to-number (or (cdr (assoc "Line" record)) "1"))
            (string-to-number (or (cdr (assoc "Column" record)) "-1"))))))

(defun vellum--inverse-search (page x y word)
  (pcase (condition-case err
             (vellum-synctex-inverse buffer-file-name page x y)
           (error (message "%s" (error-message-string err)) nil))
    (`(,file ,line ,column)
     (if (not (file-exists-p file))
         (message "SyncTeX points to %s, which is not there" file)
       (let ((buffer (find-file-noselect file)))
         (pop-to-buffer buffer '((display-buffer-reuse-window
                                  display-buffer-use-some-window)
                                 (inhibit-same-window . t)))
         (push-mark nil t)
         (goto-char (point-min))
         (forward-line (1- line))
         ;; SyncTeX knows the line; the word under the click finds the spot.
         (cond ((and (> column 0)) (move-to-column column))
               ((and word (not (string-empty-p word))
                     (search-forward word (line-end-position 3) t))
                (goto-char (match-beginning 0)))
               (t (back-to-indentation)))
         (when (fboundp 'pulse-momentary-highlight-one-line)
           (pulse-momentary-highlight-one-line)))))
    (_ (message "SyncTeX has no source for that spot"))))

(defun vellum-pdf-for-buffer ()
  "The PDF built from the current buffer.
Honours `vellum-pdf-file', then AUCTeX's master file, then the file's
own name."
  (cond (vellum-pdf-file (expand-file-name vellum-pdf-file))
        ((and (bound-and-true-p TeX-mode-p) (fboundp 'TeX-active-master))
         (expand-file-name (funcall 'TeX-active-master "pdf")
                           (and (fboundp 'TeX-master-directory)
                                (funcall 'TeX-master-directory))))
        (buffer-file-name
         (concat (file-name-sans-extension buffer-file-name) ".pdf"))))

;;;###autoload
(defun vellum-show (pdf)
  "Show PDF beside the current window without leaving it.  Return its buffer."
  (interactive "fPDF: ")
  (let ((buffer (find-file-noselect pdf)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'vellum-mode) (vellum-mode)))
    (display-buffer buffer vellum-display-buffer-action)
    ;; The window has its view now, not at the next redisplay.
    (vellum--sync-views)
    buffer))

;;;###autoload
(defun vellum-forward-search ()
  "Show in the PDF the place that point's line was set."
  (interactive)
  (let ((pdf (funcall vellum-pdf-function))
        (source buffer-file-name)
        (line (line-number-at-pos nil t))
        (column (current-column)))
    (unless (and pdf (file-exists-p pdf))
      (user-error "No PDF yet%s" (if pdf (format ": %s" pdf) "")))
    (unless source (user-error "This buffer has no file"))
    (with-current-buffer (vellum-show pdf)
      ;; In a PDF shown twice, the window last used is the one that moves.
      (let* ((view (vellum--view))
             (jump (lambda ()
                     (if-let* ((boxes (vellum-synctex-forward pdf source line column)))
                         (vellum--send view "sync" boxes)
                       (message "SyncTeX has no place for line %d" line)))))
        (if (vellum--view-loaded view)
            (funcall jump)
          (push jump (vellum--view-after-load view)))))))


;;; AUCTeX

(defvar TeX-view-program-list)
(defvar TeX-view-program-selection)
(defvar TeX-source-correlate-mode)
(defvar TeX-source-correlate-method)
(defvar TeX-source-correlate-start-server)

;;;###autoload
(defun vellum-auctex-view ()
  "View the current document's PDF in Vellum, at point's line."
  (vellum-forward-search))

;;;###autoload
(defun vellum-auctex-setup ()
  "Make Vellum the viewer AUCTeX uses for PDFs, with SyncTeX on."
  (add-to-list 'TeX-view-program-list '("Vellum" vellum-auctex-view))
  (setf (alist-get 'output-pdf TeX-view-program-selection) '("Vellum"))
  (setq TeX-source-correlate-method 'synctex
        TeX-source-correlate-start-server nil)
  (when (fboundp 'TeX-source-correlate-mode)
    (funcall 'TeX-source-correlate-mode 1)))

(provide 'vellum)
;;; vellum.el ends here
