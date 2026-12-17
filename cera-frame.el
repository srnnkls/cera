;;; cera-frame.el --- Write into a cera field held in a child frame  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Maintainer: Sören Nikolaus <soeren@code17.io>
;; URL: https://github.com/srnnkls/cera
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (cera "0.1.0"))
;; Keywords: convenience, tools

;; This file is not part of GNU Emacs.

;;; Commentary:

;; `cera-frame-read-stack' reads a field without putting a line into the
;; buffer it is opened for.  The source is bracketed with overlays as it
;; is by the in-buffer reader, the rows the input takes are held open by
;; an overlay string below it, and the input itself is written in a child
;; frame laid over those rows, where it is an ordinary in-buffer field in
;; a buffer of its own.  The buffer keeps every line it had, so the line
;; numbers below the field stay where they were however long the input
;; grows.  `cera-input-backend' chooses it wherever a child frame can be shown.

;;; Code:

(require 'cera)
(require 'delsel)

(defcustom cera-frame-scroll-parent nil
  "Whether \"the other window\" from inside the field is the one it is read over.
The frame holds one window of its own, so the scroll commands take
whichever window Emacs reaches next — a neighbour of the frame, or one
on another visible frame.  Non-nil points them at the buffer the field
was opened over instead."
  :type 'boolean
  :group 'cera)

(defcustom cera-frame-host-modifiers '(super)
  "Modifiers whose global bindings run from the window the field is read over.
The field holds a frame of one window, so a global command that moves
between windows, switches workspaces or reads the buffer around it
would see only that frame.  A key carrying one of these modifiers runs
its global binding from the window the field is read over instead, as
it would with the field written in the buffer, and the keyboard comes
back to the field once that window is selected again.  A binding that
writes text, as `delete-selection-mode' marks one, still writes into
the field."
  :type '(repeat (choice (const super) (const hyper) (const alt)))
  :group 'cera)

(defcustom cera-frame-parameters '((persp-ignore-wconf . t))
  "Extra parameters put on the child frame the input is written in.
They tell the workspace managers that keep a layout per frame to leave
it alone: one restoring a saved layout into whatever frame is selected
reaches the child frame while the field holds the keyboard, and lays
the workspace's buffers over the input.  The default carries the flag
`persp-mode' reads; add what another manager reads beside it."
  :type '(alist :key-type symbol :value-type sexp)
  :group 'cera)

(defcustom cera-slide-over-width 0.5
  "Fraction of the window's body width a slide-over covers.
`cera-slide-over' lays its frame over this part of the window's body,
measured from the right edge, and leaves the rest of the body visible
to its left."
  :type '(number :tag "Fraction of the body width")
  :group 'cera)

(defun cera-frame--fringes (window)
  "Return the pixels of WINDOW's left and right fringes, as a list.
The child frame takes the same, so that its text area is the window's:
a window without a right fringe gives its last column to the
continuation mark, which moves the centre a line is aligned on."
  (let ((fringes (window-fringes window)))
    (list (or (nth 0 fringes) 0) (or (nth 1 fringes) 0))))

(cl-defstruct (cera-frame--field (:constructor cera-frame--make-field))
  "A field read over PARENT, shown in WINDOW, written in CHILD.
SESSION draws the panes above the input in PARENT.  INPUT is the pane
the rows are decorated for, and HOLDER the overlay holding ROWS rows
open under FRAME: it hangs off ANCHOR, the newline closing the line
above the rows, or the end of the buffer where that line has none, and
BELOW is non-nil when the rows follow ANCHOR's row rather than precede
the one after it.  ALIGNED is the prefix the rows sit behind in CHILD,
SOURCE-PREFIX the one they sit behind in PARENT, BINDINGS what PARENT
had before the field borrowed its settings, and PLACED what the
frame's position was last worked out from.  RISE is the pixels from
the top of the held rows to the row the anchor closes."
  parent window child frame session input holder anchor below rows
  aligned source-prefix bindings placed under under-rows rise)

(defvar-local cera-frame--field nil
  "The field written in a child frame over this buffer, or in it.")

(defun cera-frame--window ()
  "Return the window a frame field over the current buffer is laid on, or nil.
The selected window where it shows the buffer, or else any window on a
graphic display that does."
  (when (and (display-graphic-p) (not noninteractive))
    (if (eq (window-buffer (selected-window)) (current-buffer))
        (selected-window)
      (seq-find (lambda (window) (display-graphic-p (window-frame window)))
                (get-buffer-window-list (current-buffer) nil t)))))

(defun cera-frame--available-p ()
  "Return non-nil when a child frame can be laid over the current buffer."
  (and (cera-frame--window) t))

(defun cera-frame--anchor (panes input)
  "Return where the rows of INPUT hang in PANES, as a cons of (ANCHOR . BELOW).
ANCHOR is the newline closing the last line of the bounded pane before
INPUT, or of the current line, where the in-buffer reader's field opens;
where that line has no newline it is the end of the buffer.  BELOW is
non-nil in that case, the rows following ANCHOR's row rather than
preceding the row of the line after it."
  (let* ((before (cl-subseq panes 0 (cl-position input panes)))
         (source (cl-find-if #'cera-pane-bounds (reverse before)))
         (end (save-excursion
                (when source
                  (let ((bounds (cera-pane-bounds source)))
                    (goto-char (max (car bounds) (1- (cdr bounds))))))
                (line-end-position))))
    (cons end (= end (point-max)))))

(defun cera-frame--source-prefix (panes input)
  "Return the prefix the lines the rows of INPUT follow are drawn behind.
It is read off the first line of the bounded pane before INPUT in PANES,
or the current line, before that line is bracketed."
  (let* ((before (cl-subseq panes 0 (cl-position input panes)))
         (source (cl-find-if #'cera-pane-bounds (reverse before)))
         (origin (save-excursion
                   (when source (goto-char (car (cera-pane-bounds source))))
                   (line-beginning-position))))
    (cera--prefix-text (get-char-property origin 'line-prefix))))

(defconst cera-frame--copied-locals
  '(cera-input-prefix cera-input-prefix-width cera-indent
                      cera-completion-space cera-completion-function
                      cera-input-fontifier cera-borrowed-locals)
  "Settings the child buffer takes over from the buffer the field is read for.")

(defun cera-frame--display-through-parent (buffer alist)
  "Display BUFFER by ALIST from the window the field is read over.
A command run in the child frame would otherwise have `display-buffer'
choose a window on that frame, which cannot be split, and open a frame
of its own instead."
  (when-let* ((field cera-frame--field)
              (window (cera-frame--field-window field))
              ((window-live-p window)))
    (with-selected-window window
      (let ((display-buffer-overriding-action nil))
        (display-buffer buffer alist)))))

(defun cera-frame--scroll-window ()
  "Return the window the field written here is read over, or nil.
The frame holds one window of its own, so a command scrolling \"the
other window\" from inside the field would otherwise take whichever
window Emacs reaches next — a neighbour of the frame, or one on another
visible frame — rather than the buffer the field was opened over."
  (when-let* ((field cera-frame--field)
              (window (cera-frame--field-window field))
              ((window-live-p window)))
    window))

(defun cera-frame--in-host (field window command)
  "Run COMMAND from WINDOW, the one FIELD is read over, and come back.
The keyboard stays with the field's frame unless COMMAND needs it: a
minibuffer COMMAND opens is on the host window's frame, where the keys
typed into it would otherwise never arrive, and a window COMMAND leaves
selected keeps it.  Moving the keyboard switches the window system's
input method, which the macOS port crashes in when a held key repeats
it, so a command acting on the host alone never moves it."
  (let ((frame (cera-frame--field-frame field))
        (focused nil))
    (select-frame (window-frame window) t)
    (select-window window)
    (unwind-protect
        (minibuffer-with-setup-hook
            (lambda ()
              (setq focused t)
              (select-frame-set-input-focus (window-frame window)))
          (call-interactively command))
      (cond ((not (eq (selected-window) window))
             (select-frame-set-input-focus (selected-frame)))
            ((frame-live-p frame)
             (if focused
                 (select-frame-set-input-focus frame)
               (select-frame frame t))
             (select-window (frame-root-window frame)))))))

(defun cera-frame--host-command ()
  "Run a global binding on `cera-frame-host-modifiers' from the host window."
  (when-let* ((field cera-frame--field)
              (window (cera-frame--field-window field))
              ((window-live-p window))
              (keys (this-command-keys-vector))
              ((> (length keys) 0))
              ((seq-intersection (event-modifiers (aref keys 0))
                                 cera-frame-host-modifiers))
              (command this-command)
              ((eq command (lookup-key (current-global-map) keys)))
              ((not (and (symbolp command) (get command 'delete-selection)))))
    (setq this-command
          (lambda ()
            (interactive)
            (setq this-command command)
            (cera-frame--in-host field window command)))))

(defun cera-frame--child (field)
  "Return a fresh buffer for FIELD's input, set up as the parent has it."
  (let ((parent (cera-frame--field-parent field))
        (child (generate-new-buffer " *cera-frame*" t)))
    (with-current-buffer child
      (text-mode)
      ;; Wear the parent's faces, not those a mode dimming buffers without a
      ;; file gave this one as `text-mode' set it up.
      (setq-local face-remapping-alist
                  (copy-tree (buffer-local-value 'face-remapping-alist parent)))
      (dolist (symbol cera-frame--copied-locals)
        (set (make-local-variable symbol) (buffer-local-value symbol parent)))
      (add-hook 'pre-command-hook #'cera-frame--host-command nil t)
      (setq-local cera-frame--field field
                  cera--origin-buffer parent
                  cera-space-below 0
                  cera-input-max-width nil
                  display-buffer-overriding-action
                  '(cera-frame--display-through-parent)
                  other-window-scroll-default
                  (and cera-frame-scroll-parent #'cera-frame--scroll-window)
                  mode-line-format nil
                  header-line-format nil
                  tab-line-format nil
                  display-line-numbers nil
                  left-margin-width 0
                  right-margin-width 0
                  indicate-empty-lines nil
                  show-trailing-whitespace nil
                  scroll-margin 0
                  maximum-scroll-margin 0
                  scroll-conservatively 0))
    child))

(defun cera-frame--background (buffer)
  "Return the background of the frame around the field, BUFFER's own.
Only the input wears the field's face, so the bracket beside it and the
room past its width stand on the buffer's ground."
  (with-current-buffer buffer (cera--background)))

(defun cera-frame--parameters (parent background &optional fringes)
  "Return the parameters of a child frame over PARENT, drawn on BACKGROUND.
FRINGES are the left and right fringe pixels, none by default.
`cera-frame-parameters' comes first, where a parameter it names is the
one the frame is made with."
  (append
   cera-frame-parameters
   `((parent-frame . ,parent)
     (font . ,(frame-parameter parent 'font))
     (line-spacing . ,(frame-parameter parent 'line-spacing))
     (background-color . ,background)
     (minibuffer . nil)
     (undecorated . t)
     (visibility . nil)
     (width . 1) (height . 1)
     (min-width . 0) (min-height . 0)
     (border-width . 0)
     (internal-border-width . 0)
     (child-frame-border-width . 0)
     (left-fringe . ,(or (nth 0 fringes) 0))
     (right-fringe . ,(or (nth 1 fringes) 0))
     (vertical-scroll-bars . nil)
     (horizontal-scroll-bars . nil)
     (menu-bar-lines . 0)
     (tool-bar-lines . 0)
     (tab-bar-lines . 0)
     (no-special-glyphs . t)
     (unsplittable . t)
     (no-other-frame . t)
     (desktop-dont-save . t)
     (cursor-type . t)
     (no-accept-focus . nil)
     (no-focus-on-map . nil))))

(defun cera-frame--make-child (window buffer background)
  "Create a child frame over WINDOW showing BUFFER on BACKGROUND, still invisible.
It is a child of WINDOW's frame and takes WINDOW's fringes.  The frame
hooks are held off: a workspace manager would take the frame for a new
workspace and put its own buffer in it."
  (let* ((parent (window-frame window))
         (before-make-frame-hook nil)
         (after-make-frame-functions nil)
         (frame (make-frame (cera-frame--parameters
                             parent background (cera-frame--fringes window)))))
    (set-face-background 'fringe (face-background 'fringe parent t) frame)
    (let ((view (frame-root-window frame)))
      (set-window-buffer view buffer)
      (set-window-dedicated-p view 'cera)
      (set-window-parameter view 'mode-line-format 'none)
      (set-window-parameter view 'header-line-format 'none))
    frame))

(defun cera-frame--make-frame (field)
  "Create the child frame FIELD's input is written in, still invisible."
  (cera-frame--make-child (cera-frame--field-window field)
                          (cera-frame--field-child field)
                          (cera-frame--background (cera-frame--field-parent field))))

(defun cera-frame--focus (frame)
  "Give the keyboard to FRAME and select the one window it holds."
  (select-frame-set-input-focus frame)
  (select-window (frame-root-window frame)))

(defun cera-frame--content-height (field)
  "Return the pixels FIELD's input takes in its child frame, room and all.
The line before the input, which the window keeps scrolled out of
sight, is left out; the measure is taken with the window unscrolled,
since it comes back short of what is scrolled away."
  (let* ((frame (cera-frame--field-frame field))
         (view (frame-root-window frame))
         (limit (frame-pixel-height (frame-parent frame)))
         (vscroll (window-vscroll view t)))
    (with-current-buffer (cera-frame--field-child field)
      (set-window-vscroll view 0 t)
      (prog1 (cdr (window-text-pixel-size view (cera--session-begin cera--active)
                                          (point-max) nil limit))
        (set-window-vscroll view vscroll t)))))

(defun cera-frame--rows-text (field rows)
  "Return ROWS bracketed rows to hold open under FIELD's source.
They are drawn as the in-buffer reader draws the input's rows, with its
brackets, so a window the frame is not over still shows the field.
They are put before the newline closing the source line, or where the
buffer ends there after its last character, and open a row of their
own: a line the rows began would draw its prefix in front of them.
The panes under the input come after them, on the buffer's own ground
rather than the field's.  The newline or the end of the buffer closes
the last row, and `cera-space-below' is kept under it."
  (let* ((pane (cera-frame--field-input field))
         (aligned (cera-frame--field-source-prefix field))
         (below (cera-frame--field-below field))
         (text (mapconcat (lambda (index)
                            (cera--pane-decoration
                             pane (cera--pane-endpoint pane (zerop index)
                                                       (= (1+ index) rows))
                             aligned))
                          (number-sequence 0 (1- rows)) "\n"))
         (under (cera-frame--under-text field)))
    (setf (cera-frame--field-under-rows field)
          (if under (cl-count ?\n under) 0))
    (propertize
     (with-current-buffer (cera-frame--field-parent field)
       (cera--own-face
        (concat (unless (and below
                             (save-excursion
                               (goto-char (cera-frame--field-anchor field))
                               (bolp)))
                  "\n")
                text
                (and under (concat "\n" (string-remove-suffix "\n" under))))))
     'line-prefix "" 'wrap-prefix "")))

(defun cera-frame--under-text (field)
  "Return the panes under FIELD's rows as the parent draws them, or nil."
  (when-let* ((window (cera-frame--field-window field))
              ((window-live-p window))
              (panes (cl-remove-if-not #'cera--pane-visible-p
                                       (cera-frame--field-under field))))
    (with-current-buffer (cera-frame--field-parent field)
      (let ((cera--aligned (cera-frame--field-source-prefix field))
            (cera-input-prefix
             (cera--input-prefix-of (cera-frame--field-session field))))
        (mapconcat (lambda (pane)
                     (cera--virtual-text pane (window-body-width window)
                                         cera--aligned))
                   panes "")))))

(defun cera-frame--update-under (id text)
  "Put TEXT in the pane ID under the rows of the field over this buffer.
Return non-nil when the field holds a pane of that name."
  (when-let* ((field cera-frame--field)
              (pane (cl-find id (cera-frame--field-under field)
                             :key #'cera-pane-id :test #'equal)))
    (setf (cera-pane-text pane) (cera--copy-content text))
    (cera-frame--hold-rows field (cera-frame--field-rows field) t)
    (cera-frame--sync field)
    t))

(defun cera-frame--hold-rows (field rows &optional force)
  "Hold ROWS rows open under FIELD's source, redrawn when the count is new.
FORCE redraws them with the count as it was, for a pane under them."
  (when (or force (not (eql rows (cera-frame--field-rows field))))
    (setf (cera-frame--field-rows field) rows)
    (let ((holder (cera-frame--field-holder field))
          (text (cera-frame--rows-text field rows)))
      (overlay-put holder 'before-string text)
      (overlay-put holder 'line-spacing (cera-frame--space-below field))
      (setf (cera-frame--field-rise field) (cera-frame--rise field text)))))

(defun cera-frame--rise (field text)
  "Return the pixels from the top of FIELD's held rows TEXT to their last row.
A row carrying a glyph of a taller font, as the input's prefix may be,
stands taller than the window's line height, so the rows are laid out
as the window draws them, before it has drawn them.  Nil off the window."
  (let* ((window (cera-frame--field-window field))
         (parent (cera-frame--field-parent field))
         (rows (string-remove-prefix "\n" text))
         (end (cl-position ?\n rows :from-end t)))
    (cond
     ((not (window-live-p window)) nil)
     ((null end) 0)
     (t (let ((remapping (buffer-local-value 'face-remapping-alist parent))
              (spacing (buffer-local-value 'line-spacing parent)))
          (with-temp-buffer
            (setq-local face-remapping-alist remapping
                        line-spacing spacing
                        truncate-lines t)
            (insert (substring rows 0 end))
            (cdr (buffer-text-pixel-size nil window))))))))

(defun cera-frame--space-below (field)
  "Return the pixels kept under FIELD's input rows, or nil for none."
  (with-current-buffer (cera-frame--field-parent field)
    (and (> cera-space-below 0) cera-space-below)))

(defun cera-frame--row-top (window offset)
  "Return the frame coordinate of the row OFFSET pixels down WINDOW.
`pos-visible-in-window-p' counts from the top of the window, a header
line and a tab line included, while `window-inside-pixel-edges' counts
from the top of the frame with those left out.  Adding the two counts a
header line twice and lays the frame a row below the rows held for it,
so the window's own top is what the offset is taken from."
  (+ (nth 1 (window-pixel-edges window)) offset))

(defun cera-frame--placement-key (field)
  "Return what FIELD's frame position depends on, or nil off the window.
The panes drawn above the source are part of it: a pane filled in
after the field opened moves the source line down."
  (let ((window (cera-frame--field-window field)))
    (and (window-live-p window)
         (eq (window-buffer window) (cera-frame--field-parent field))
         (list (window-start window)
               (window-vscroll window t)
               (window-inside-pixel-edges window)
               (marker-position (cera-frame--field-anchor field))
               (cera-frame--field-rows field)
               (cera--session-static-overlays (cera-frame--field-session field))
               (cera-frame--field-under-rows field)
               (cera-frame--field-rise field)))))

(defun cera-frame--place (field &optional force)
  "Lay FIELD's frame over the rows held open for it, or hide it off-screen.
Nothing is worked out again while what the position depends on is as
it was, unless FORCE.  The rows are drawn before the anchor, after any
pane hung there too, and followed by the panes under them, so the row
the anchor closes is the last of those: the frame is counted back from
it."
  (let ((key (cera-frame--placement-key field))
        (frame (cera-frame--field-frame field)))
    (cond
     ((null key)
      (setf (cera-frame--field-placed field) nil)
      (when (frame-visible-p frame) (make-frame-invisible frame)))
     ((and (not force) (equal key (cera-frame--field-placed field))))
     (t
      (setf (cera-frame--field-placed field) key)
      (let* ((window (cera-frame--field-window field))
             (parent (cera-frame--field-parent field))
             (anchor (nth 3 key))
             (visible (with-current-buffer parent
                        (pos-visible-in-window-p anchor window t))))
        (if (not (consp visible))
            (when (frame-visible-p frame) (make-frame-invisible frame))
          (let* ((edges (nth 2 key))
                 (x (- (nth 0 edges) (car (cera-frame--fringes window))))
                 (y (- (cera-frame--row-top window (nth 1 visible))
                       (or (nth 7 key)
                           (* (window-default-line-height window)
                              (+ (1- (or (nth 4 key) 1)) (or (nth 6 key) 0)))))))
            (unless (equal (frame-position frame) (cons x y))
              (set-frame-position frame x y))
            (unless (frame-visible-p frame) (make-frame-visible frame)))))))))

(defun cera-frame--sync (field)
  "Size FIELD's frame to its input, hold that many rows open, and place it."
  (let ((frame (cera-frame--field-frame field))
        (window (cera-frame--field-window field))
        (child (cera-frame--field-child field)))
    (when (and (frame-live-p frame) (window-live-p window)
               (buffer-live-p child)
               (buffer-local-value 'cera--active child))
      (let* ((edges (window-inside-pixel-edges window))
             (width (+ (- (nth 2 edges) (nth 0 edges))
                       (apply #'+ (cera-frame--fringes window))))
             (line (window-default-line-height window)))
        (unless (= (frame-pixel-width frame) width)
          (set-frame-size frame width (frame-pixel-height frame) t))
        (cera-frame--cap-width field)
        (let ((height (cera-frame--content-height field)))
          (cera-frame--hold-rows field (max 1 (round height line)))
          (unless (= (frame-pixel-height frame) height)
            (set-frame-size frame width height t))
          (cera-frame--pin field)))
      (cera-frame--place field)
      (cera-frame--keep-in-window field))))

(defun cera-frame--stacked-reach (field width)
  "Return the column the widest supplied pane stacked with FIELD's input ends at.
WIDTH is the columns of the window the panes are drawn in."
  (let ((cera-input-prefix
         (cera--input-prefix-of (cera-frame--field-session field))))
    (cera--stacked-reach (append (cera--session-panes (cera-frame--field-session field))
                                 (cera-frame--field-under field))
                         width)))

(defun cera-frame--cap-width (field)
  "Narrow FIELD's window to `cera-input-max-width' columns of input.
The input still reaches as far as the widest pane stacked with it.  The
rest of the window is given to its right margin."
  (let* ((view (frame-root-window (cera-frame--field-frame field)))
         (column (frame-char-width (cera-frame--field-frame field)))
         (window (cera-frame--field-window field))
         (margin
          (with-current-buffer (cera-frame--field-child field)
            (if (not (buffer-local-value 'cera-input-max-width
                                         (cera-frame--field-parent field)))
                0
              (let* ((cera-input-prefix
                      (cera--input-prefix-of (cera-frame--field-session field)))
                     (reach (+ (string-pixel-width (cera-frame--field-aligned field))
                               (* column
                                  (max (+ (cera--text-column)
                                          (buffer-local-value
                                           'cera-input-max-width
                                           (cera-frame--field-parent field)))
                                       (cera-frame--stacked-reach
                                        field (window-body-width window))))))
                     (area (- (window-pixel-width view)
                              (apply #'+ (cera-frame--fringes view)))))
                (max 0 (/ (- area reach) column)))))))
    (unless (eql margin (or (cdr (window-margins view)) 0))
      (set-window-margins view 0 margin))))

(defun cera-frame--pin (field)
  "Show FIELD's input from its first row, the line before it scrolled away.
The display draws the window's first row taller than its text where
that row opens with the bracket, so the line before the input is left
on the screen as that row and scrolled out of sight."
  (let ((view (frame-root-window (cera-frame--field-frame field))))
    (with-current-buffer (cera-frame--field-child field)
      (set-window-start view (point-min))
      (set-window-vscroll view (window-default-line-height view) t))))

(defun cera-frame--keep-in-window (field)
  "Scroll the window FIELD is read over so its rows are within it.
The window's own point sits on the source line above the rows, so
nothing else would bring rows held past its bottom into view.  It is
scrolled a line at a time until the row closing them is shown whole,
which holds however many of them were shown before, and never past the
line they hang from."
  (when (cera-frame--placement-key field)
    (let ((window (cera-frame--field-window field))
          (anchor (marker-position (cera-frame--field-anchor field))))
      (with-current-buffer (cera-frame--field-parent field)
        (let ((start (window-start window))
              (limit (save-excursion (goto-char anchor) (line-beginning-position))))
          (when (<= start anchor)
            (save-excursion
              (goto-char start)
              (while (and (< (point) limit)
                          (not (pos-visible-in-window-p anchor window))
                          (> (vertical-motion 1 window) 0))
                (set-window-start window (min (point) limit))))
            (unless (= start (window-start window))
              (cera-frame--place field t))))))))

(defun cera-frame--sync-command ()
  "Follow the input after a command written into it."
  (when-let* ((field cera-frame--field)
              ((eq (current-buffer) (cera-frame--field-child field))))
    (cera-frame--sync field)))

(defun cera-frame--follow (window &optional _start)
  "Keep the frame over its rows as WINDOW is scrolled, resized or redrawn.
Panes redrawn above the rows are measured again, as the input's width
follows theirs."
  (when-let* ((field cera-frame--field)
              ((eq window (cera-frame--field-window field)))
              (frame (cera-frame--field-frame field))
              ((frame-live-p frame)))
    (let ((placed (cera-frame--field-placed field)))
      (if (and placed
               (not (equal (nth 5 placed)
                           (cera--session-static-overlays
                            (cera-frame--field-session field)))))
          (cera-frame--sync field)
        (cera-frame--place field)))))

(defun cera-frame--scrolled (window start)
  "Move the frame with WINDOW, which is about to show START at its top."
  (when-let* ((field cera-frame--field)
              ((eq window (cera-frame--field-window field)))
              (frame (cera-frame--field-frame field))
              ((frame-live-p frame)))
    (ignore start)
    (cera-frame--place field t)))

(defun cera-frame--show (field)
  "Put FIELD's frame up over its rows and give it the keyboard."
  (let ((frame (cera-frame--make-frame field)))
    (setf (cera-frame--field-frame field) frame)
    (cera-frame--sync field)
    (cera-frame--focus frame)))

(defun cera-frame--start (field session)
  "Draw SESSION's input as the parent would and raise FIELD's frame over it.
Runs from `cera-session-start-hook' in the child buffer, where the
in-buffer reader has just put its field."
  (setf (cera--session-aligned session) (cera-frame--field-aligned field))
  (cera--draw)
  (cera-frame--hold-rows
   field (count-lines (cera--session-begin session) (cera--session-end session)))
  (add-hook 'post-command-hook #'cera-frame--sync-command 95 t)
  (cera-frame--show field))

(defun cera-frame--abandon ()
  "Cancel the field written over this buffer, ahead of the buffer going."
  (when-let* ((field cera-frame--field)
              (child (cera-frame--field-child field))
              ((buffer-live-p child)))
    (with-current-buffer child
      (when cera--active (cera--release)))))

(defvar cera-frame--fields nil
  "The fields being written in a child frame now, newest first.")

(defun cera-frame--taken-p (field)
  "Return the buffer laid over FIELD's input in its own frame, or nil.
The frame holds one window, dedicated to the buffer the input is
written in; a command reaching the frame while it has the keyboard —
a workspace manager restoring a layout into whatever frame is
selected — leaves another buffer there instead."
  (when-let* ((frame (cera-frame--field-frame field))
              ((frame-live-p frame))
              (child (cera-frame--field-child field))
              ((buffer-live-p child))
              ((not (get-buffer-window child frame)))
              (view (frame-selected-window frame)))
    (window-buffer view)))

(defvar cera-frame--reclaiming nil
  "Whether a field is being given back, the hook held off while it is.")

(defun cera-frame--reclaim ()
  "Give back a field whose frame another command has put its own buffer in.
The field is released as it is for a command that takes the buffer
whole: what was written goes on the kill ring and the reader returns
once the command does.  The buffer put in the frame is shown in the
window the field was read over, where the command meant it to go."
  (unless cera-frame--reclaiming
    (let ((cera-frame--reclaiming t))
      (dolist (field (copy-sequence cera-frame--fields))
        (when-let* ((taken (cera-frame--taken-p field)))
          (let ((child (cera-frame--field-child field))
                (window (cera-frame--field-window field)))
            (with-current-buffer child
              (when cera--active (cera--release)))
            (when (window-live-p window)
              (select-frame-set-input-focus (window-frame window))
              (select-window window)
              (unless (eq taken child)
                (set-window-buffer window taken)))))))))

(defun cera-frame--rehost (field)
  "Return the window FIELD's frame is laid over.
Nil comes back where no window shows its buffer.  A workspace
switched away takes the window, or puts another buffer in it, and one
switched back shows the buffer in a window made anew: the frame follows
the buffer to the window showing it on the frame it is a child of."
  (let ((window (cera-frame--field-window field))
        (parent (cera-frame--field-parent field))
        (frame (cera-frame--field-frame field)))
    (if (and (window-live-p window) (eq (window-buffer window) parent))
        window
      (when-let* (((buffer-live-p parent))
                  ((frame-live-p frame))
                  (window (get-buffer-window parent (frame-parent frame))))
        (setf (cera-frame--field-window field) window)))))

(defun cera-frame--follow-windows ()
  "Lay every field's frame over the window showing its buffer, or hide it.
The hooks placing a frame otherwise run for its buffer's windows alone,
and leave it standing over whatever replaced them."
  (dolist (field cera-frame--fields)
    (when (frame-live-p (cera-frame--field-frame field))
      (cera-frame--rehost field)
      (cera-frame--place field))))

(defun cera-frame--return (&rest _)
  "Give the keyboard back to the field whose window was selected again.
A key on `cera-frame-host-modifiers' left the field for the window it is
read over; the field is written there, so selecting that window is
selecting the field.  The frame is raised from a timer: raising it while
redisplay runs this hook crashes the macOS port mid input-method switch."
  (run-at-time 0 nil #'cera-frame--focus-field (selected-window)))

(defun cera-frame--focus-field (window)
  "Give the keyboard to the field read over WINDOW, if it is still selected."
  (when-let* (((eq window (selected-window)))
              (field (seq-find (lambda (field)
                                 (eq (cera-frame--field-window field) window))
                               cera-frame--fields))
              (frame (cera-frame--field-frame field))
              ((frame-live-p frame))
              (child (cera-frame--field-child field))
              ((buffer-local-value 'cera--active child)))
    (cera-frame--focus frame)))

(defconst cera-frame--parent-locals
  '(cera--active cera--field-buffer cera-frame--field
                 cursor-in-non-selected-windows global-hl-line-mode
                 global-hl-line-buffers
                 kill-buffer-hook pre-redisplay-functions window-scroll-functions
                 window-size-change-functions window-configuration-change-hook
                 cera-update-pane-functions)
  "Settings borrowed in the buffer a frame field is read for.")

(defun cera-frame--open (field)
  "Draw FIELD's panes in its parent and hold the parent's settings for it."
  (setf (cera-frame--field-bindings field)
        (cera--remember-locals cera-frame--parent-locals))
  (unless cera-frame--fields
    (add-hook 'window-configuration-change-hook #'cera-frame--reclaim)
    (add-hook 'window-configuration-change-hook #'cera-frame--follow-windows 90)
    (add-hook 'window-selection-change-functions #'cera-frame--return))
  (push field cera-frame--fields)
  (setq-local cera--active (cera-frame--field-session field)
              cera--field-buffer (cera-frame--field-child field)
              cera-frame--field field
              cursor-in-non-selected-windows nil)
  (cera--hold-off-hl-line (cera-frame--field-session field))
  (add-hook 'kill-buffer-hook #'cera-frame--abandon -100 t)
  (add-hook 'cera-update-pane-functions #'cera-frame--update-under nil t)
  (add-hook 'pre-redisplay-functions #'cera-frame--follow nil t)
  (add-hook 'window-scroll-functions #'cera-frame--scrolled nil t)
  (add-hook 'window-size-change-functions #'cera--resize nil t)
  (add-hook 'window-configuration-change-hook #'cera--resize nil t)
  (let ((anchor (cera-frame--field-anchor field)))
    (setf (cera-frame--field-holder field)
          (make-overlay anchor (if (cera-frame--field-below field)
                                   anchor
                                 (1+ anchor))
                        nil t nil))
    ;; Above the panes' own, so that where both hang off the end of the
    ;; buffer the rows come after them.
    (overlay-put (cera-frame--field-holder field) 'priority 1002)
    (overlay-put (cera-frame--field-holder field) 'face (cera--pane-face)))
  (cera--draw-static (cera-frame--field-session field)))

(defun cera-frame--close (field)
  "Take FIELD's frame down and put its parent back as it was."
  (let ((frame (cera-frame--field-frame field))
        (child (cera-frame--field-child field))
        (parent (cera-frame--field-parent field))
        (window (cera-frame--field-window field))
        (session (cera-frame--field-session field)))
    (setq cera-frame--fields (delq field cera-frame--fields))
    (unless cera-frame--fields
      (remove-hook 'window-configuration-change-hook #'cera-frame--reclaim)
      (remove-hook 'window-configuration-change-hook #'cera-frame--follow-windows)
      (remove-hook 'window-selection-change-functions #'cera-frame--return))
    (when (frame-live-p frame) (delete-frame frame t))
    (when (buffer-live-p child) (kill-buffer child))
    (when (buffer-live-p parent)
      (with-current-buffer parent
        (when-let* ((holder (cera-frame--field-holder field)))
          (delete-overlay holder))
        (mapc #'delete-overlay (cera--session-static-overlays session))
        (mapc #'delete-overlay (cera--session-overlays session))
        (cera--restore-bindings (cera-frame--field-bindings field))
        (cera--restore-hl-line session)))
    (when (window-live-p window)
      (save-current-buffer
        (select-frame-set-input-focus (window-frame window))
        (select-window window)))))

;;;###autoload
(defun cera-frame-read-stack (panes table &optional keymap)
  "Read the input of PANES in a child frame over the buffer, completing on TABLE.
The panes are as `cera-read-stack' describes them, and KEYMAP
supplements the input bindings the same way.  The buffer gets no line
put into it: the bounded panes are bracketed where they are, the rows
the input takes are held open below them, and the input is written in a
frame laid over those rows.  Supplied panes following the input up to
the next bounded one are drawn under the rows, outside the frame; the
rest stay where the buffer has them.  Where no frame can be shown the
field is read in the buffer instead."
  (if (not (cera-frame--available-p))
      (cera-read-stack-in-buffer panes table keymap)
    (when cera--active (user-error "A field is already open"))
    (setq panes (cera--validate-panes panes))
    ;; A buffer that redraws itself while the field is open moves the lines
    ;; the bounded panes bracket, and the brackets are redrawn from these.
    (dolist (pane panes)
      (when-let* ((range (cera-pane-bounds pane)))
        (setf (cera-pane-bounds pane)
              (cons (copy-marker (car range)) (copy-marker (cdr range))))))
    (let* ((input (cl-find 'input panes :key #'cera-pane-kind))
           (under (cl-loop for pane in (cdr (memq input panes))
                           until (cera-pane-bounds pane) collect pane))
           (anchor (cera-frame--anchor panes input))
           (field (cera-frame--make-field
                   :parent (current-buffer) :window (cera-frame--window)
                   :input input :under under
                   :anchor (copy-marker (car anchor)) :below (cdr anchor)
                   :source-prefix (cera-frame--source-prefix panes input)
                   :aligned (concat (cera--line-number-pad)
                                    (cera-frame--source-prefix panes input)))))
      (setf (cera-frame--field-session field)
            (cera--make-session
             :buffer (current-buffer) :input input
             :aligned (cera-frame--source-prefix panes input)
             :panes (cl-remove-if (lambda (pane) (memq pane under)) panes)
             :tail (copy-marker (car anchor))))
      (save-window-excursion
        (unwind-protect
            (progn
              (setf (cera-frame--field-child field) (cera-frame--child field))
              (cera-frame--open field)
              (with-current-buffer (cera-frame--field-child field)
                (let ((cera-session-start-hook
                       (cons (lambda (session) (cera-frame--start field session))
                             cera-session-start-hook)))
                  (cera-read-stack-in-buffer (list input) table keymap))))
          (cera-frame--close field)
          (set-marker (cera-frame--field-anchor field) nil)
          (dolist (pane panes)
            (when-let* ((range (cera-pane-bounds pane)))
              (set-marker (car range) nil)
              (set-marker (cdr range) nil))))))))

;;;; Slide-over

(cl-defstruct (cera-frame--slide (:constructor cera-frame--make-slide))
  "BUFFER shown in FRAME, a child of PARENT laid over the right of WINDOW.
ON-CLOSE is called once FRAME is gone, and BINDINGS are what BUFFER had
before the slide-over borrowed its settings."
  buffer window parent frame on-close bindings)

(defvar-local cera-frame--slide nil
  "The slide-over showing this buffer, or nil.")

(defvar cera-frame--slides nil
  "The slide-overs open now, newest first.")

(defvar-keymap cera-frame--slide-map
  :doc "Keys closing the slide-over its buffer is shown in."
  "q" #'cera-frame--slide-quit
  "C-g" #'cera-frame--slide-quit)

(defvar cera-frame--slide-map-alist
  `((cera-frame--slide . ,cera-frame--slide-map))
  "The slide-over's keys, above the buffer's own maps and Evil's.")

(defun cera-frame--slide-edges (window)
  "Return the frame position and text size of a slide-over on WINDOW, as a list.
The list holds the left and top pixels in WINDOW's frame and the width
and height of the frame's text area: the right `cera-slide-over-width'
of WINDOW's body at its full height.  The frame's fringes are WINDOW's,
the left one standing in the body and the right one over WINDOW's own."
  (pcase-let* ((`(,left ,top ,right ,bottom) (window-inside-pixel-edges window))
               (width (round (* (min 1 (max 0 cera-slide-over-width))
                                (- right left)))))
    (list (- right width (car (cera-frame--fringes window)))
          top width (- bottom top))))

(defun cera-frame--slide-hscroll (hscroll indent end room)
  "Return the horizontal scroll showing a line's text in ROOM columns.
The text runs from column INDENT to column END and HSCROLL is the
scroll now.  The least change showing the whole text is taken, and
where it is wider than ROOM, its start."
  (max 0 (min indent (max hscroll (- end room)))))

(defun cera-frame--keep-line (window keep-line covered)
  "Scroll WINDOW so line KEEP-LINE stays left of the COVERED pixels at its right.
A line wider than the room left is scrolled horizontally where WINDOW
truncates its lines; one that wraps runs on under the cover.  WINDOW's
point moves to the line's indentation where the line is out of view or
the scroll changes, which keeps redisplay from scrolling it back."
  (pcase-let* ((buffer (window-buffer window))
               (`(,position ,indent ,end)
                (with-current-buffer buffer
                  (save-excursion
                    (goto-char (point-min))
                    (forward-line (1- keep-line))
                    (back-to-indentation)
                    (list (point) (current-column)
                          (progn (end-of-line) (current-column))))))
               (gutter (with-selected-window window
                         (if (bound-and-true-p display-line-numbers)
                             (line-number-display-width t)
                           0)))
               (room (/ (- (window-body-width window t) covered gutter)
                        (frame-char-width (window-frame window))))
               (hscroll (window-hscroll window))
               (scroll (if (or (buffer-local-value 'truncate-lines buffer)
                               (truncated-partial-width-window-p window)
                               (> hscroll 0))
                           (cera-frame--slide-hscroll hscroll indent end room)
                         hscroll)))
    (unless (= scroll hscroll)
      (set-window-hscroll window scroll))
    (unless (and (= scroll hscroll) (pos-visible-in-window-p position window))
      (set-window-point window position))))

(defun cera-frame--slide-place (slide)
  "Lay SLIDE's frame over the right of its window as the window is now."
  (let ((frame (cera-frame--slide-frame slide)))
    (pcase-let ((`(,x ,y ,width ,height)
                 (cera-frame--slide-edges (cera-frame--slide-window slide))))
      (set-frame-size frame width height t)
      (set-frame-position frame x y))))

(defun cera-frame--slide-show (slide)
  "Lay SLIDE's frame over the right of its window and give it the keyboard."
  (let* ((window (cera-frame--slide-window slide))
         (frame (cera-frame--make-child
                 window (cera-frame--slide-buffer slide)
                 (cera-frame--background (window-buffer window)))))
    (setf (cera-frame--slide-frame slide) frame)
    (cera-frame--slide-place slide)
    (make-frame-visible frame)
    (cera-frame--focus frame)))

(defun cera-frame--slide-relayout (&rest _)
  "Lay every slide-over whose window and frame are live over its window again."
  (dolist (slide cera-frame--slides)
    (when (and (window-live-p (cera-frame--slide-window slide))
               (frame-live-p (cera-frame--slide-frame slide)))
      (cera-frame--slide-place slide))))

(defun cera-frame--slide-close (slide)
  "Take SLIDE's frame down, put its buffer's settings back and call its ON-CLOSE.
The keyboard goes back to the window the frame was laid over where the
frame still had it.  The buffer is left alive."
  (when (memq slide cera-frame--slides)
    (setq cera-frame--slides (delq slide cera-frame--slides))
    (unless cera-frame--slides
      (remove-hook 'window-selection-change-functions #'cera-frame--slide-return)
      (remove-hook 'window-size-change-functions #'cera-frame--slide-relayout)
      (remove-function after-focus-change-function #'cera-frame--slide-return))
    (let ((buffer (cera-frame--slide-buffer slide))
          (window (cera-frame--slide-window slide))
          (frame (cera-frame--slide-frame slide)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'kill-buffer-hook #'cera-frame--slide-quit t)
          (cera--restore-bindings (cera-frame--slide-bindings slide))))
      (when (and (eq (selected-frame) frame) (window-live-p window))
        (select-frame-set-input-focus (window-frame window))
        (select-window window))
      (when (frame-live-p frame) (delete-frame frame t))
      (when-let* ((on-close (cera-frame--slide-on-close slide)))
        (funcall on-close)))))

(defun cera-frame--slide-quit ()
  "Close the slide-over showing this buffer."
  (interactive)
  (when cera-frame--slide
    (cera-frame--slide-close cera-frame--slide)))

(defun cera-frame--slide-left-p (slide)
  "Return non-nil when SLIDE's frame is gone or its parent has the keyboard again.
The minibuffer, which a command in the frame reads on the parent, does
not count."
  (or (not (frame-live-p (cera-frame--slide-frame slide)))
      (and (eq (selected-frame) (cera-frame--slide-parent slide))
           (not (window-minibuffer-p (selected-window))))))

(defun cera-frame--slide-close-left ()
  "Close every slide-over whose parent frame has the keyboard again."
  (dolist (slide (copy-sequence cera-frame--slides))
    (when (cera-frame--slide-left-p slide)
      (cera-frame--slide-close slide))))

(defun cera-frame--slide-return (&rest _)
  "Close the slide-overs the keyboard left, from a timer.
Deleting a frame while redisplay runs the selection hooks is what the
macOS port crashes in, as raising one is."
  (run-at-time 0 nil #'cera-frame--slide-close-left))

;;;###autoload
(defun cera-slide-over (buffer window keep-line on-close)
  "Show BUFFER in a child frame slid over the right part of WINDOW's body.
The frame covers the right `cera-slide-over-width' of the body at its
full height, laid over it again whenever WINDOW's size changes, and
WINDOW scrolls so that line KEEP-LINE of its buffer stays visible to
the left of the frame.  The frame is made with the
parameters, background and fringes of the frames fields are read in.
It closes on \\`q' or \\`C-g' in BUFFER, or when focus returns to
WINDOW's frame, and then calls ON-CLOSE with no arguments; BUFFER is
left alive.  Return the child frame.  Signal a `user-error' where
WINDOW's frame cannot hold a child frame, or BUFFER is already shown in
a slide-over."
  (unless (display-graphic-p (window-frame window))
    (user-error "A slide-over needs a graphic display"))
  (when (buffer-local-value 'cera-frame--slide buffer)
    (user-error "%s is already in a slide-over" (buffer-name buffer)))
  (let ((slide (cera-frame--make-slide
                :buffer buffer :window window :parent (window-frame window)
                :on-close on-close)))
    (cera-frame--keep-line window keep-line
                           (+ (nth 2 (cera-frame--slide-edges window))
                              (car (cera-frame--fringes window))))
    (cera-frame--slide-show slide)
    (with-current-buffer buffer
      (setf (cera-frame--slide-bindings slide)
            (cera--remember-locals '(cera-frame--slide emulation-mode-map-alists)))
      (setq-local cera-frame--slide slide
                  emulation-mode-map-alists
                  (cons 'cera-frame--slide-map-alist emulation-mode-map-alists))
      (add-hook 'kill-buffer-hook #'cera-frame--slide-quit nil t))
    (unless cera-frame--slides
      (add-hook 'window-selection-change-functions #'cera-frame--slide-return)
      (add-hook 'window-size-change-functions #'cera-frame--slide-relayout)
      (add-function :after after-focus-change-function #'cera-frame--slide-return))
    (push slide cera-frame--slides)
    (cera-frame--slide-frame slide)))

(provide 'cera-frame)
;;; cera-frame.el ends here
