;;; cera-test.el --- Tests for cera  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cera)

(when (require 'corfu nil t) (require 'corfu-auto nil t))

(defvar corfu-auto)
(defvar corfu-auto-delay)
(defvar corfu-auto-trigger)
(defvar corfu-map)
(defvar corfu--index)
(defvar corfu--candidates)
(defvar corfu-count)
(defvar corfu-min-width)
(defvar corfu-max-width)
(defvar evil-state)
(defvar evil-insert-state-map)
(defvar evil-mode-map-alist)
(declare-function corfu-mode "ext:corfu" (&optional arg))
(declare-function corfu-next "ext:corfu" (&optional n))
(declare-function corfu-previous "ext:corfu" (&optional n))
(declare-function corfu-insert "ext:corfu" ())
(declare-function corfu-quit "ext:corfu" ())
(declare-function corfu--setup "ext:corfu" (beg end table pred))
(declare-function corfu--exhibit "ext:corfu" ())
(declare-function evil-local-mode "ext:evil-core" (&optional arg))
(declare-function evil-normal-state "ext:evil-states" (&optional arg))
(declare-function evil-define-key* "ext:evil-core" (state keymap key def &rest bindings))

(defun cera-test--input ()
  "Return the active reader's literal input."
  (buffer-substring-no-properties
   (cera--session-begin cera--active)
   (cera--session-end cera--active)))

(defmacro cera-test--reading (interaction &rest body)
  "Run BODY with INTERACTION standing in for recursive keyboard input."
  (declare (indent 1) (debug (form body)))
  `(cl-letf (((symbol-function 'recursive-edit) ,interaction)
             ((symbol-function 'exit-recursive-edit) #'ignore))
     ,@body))

(defmacro cera-test--should-quit (form)
  "Assert that FORM signals `quit', which is not an error condition."
  (declare (indent 0) (debug (form)))
  `(should (eq (condition-case nil (progn ,form 'returned) (quit 'quit)) 'quit)))

(defun cera-test--reserved-lines ()
  "Return the lines the active field is holding free, or nil for none."
  (when-let* ((spacer (cera--session-spacer cera--active))
              (text (overlay-get spacer 'after-string)))
    (length text)))

(defun cera-test--source-ranges ()
  "Return the sorted ranges visibly underlined by the active input reader."
  (sort (cl-loop for overlay in (overlays-in (point-min) (point-max))
                 when (eq (overlay-get overlay 'face) 'cera-source)
                 collect (cons (overlay-start overlay) (overlay-end overlay)))
        (lambda (a b) (< (car a) (car b)))))

(defun cera-test--draw-allocations ()
  "Return how many overlays one redraw of the active field allocates."
  (let ((calls 0)
        (original (symbol-function 'make-overlay)))
    (cl-letf (((symbol-function 'make-overlay)
               (lambda (&rest arguments)
                 (setq calls (1+ calls))
                 (apply original arguments))))
      (cera--draw))
    calls))

(ert-deftest cera-redraw-allocation-is-independent-of-field-length ()
  "A redraw allocates no more overlays for a long field than a short one.
Every line of the field is bracketed the same way but its last, so the
decoration is bounded whatever the field runs to, and a keystroke in a
long field costs what a keystroke in a short one does."
  (let ((allocations nil))
    (dolist (lines '(2 20))
      (with-temp-buffer
	(insert "alpha\nbravo\n")
	(goto-char 1)
	(let ((calls 0))
	  (cera-test--reading
	      (lambda ()
		(dotimes (_ lines) (insert "word word word\n"))
		(setq calls (cera-test--draw-allocations))
		(cera-cancel))
	    (condition-case nil (cera-read nil "") (quit nil)))
	  (push calls allocations))))
    (should (= (nth 0 allocations) (nth 1 allocations)))))

(ert-deftest cera-leaves-room-below-the-input ()
  "`cera-space-below' pixels sit under the input's last row."
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (let ((cera-space-below 8))
      (cera-test--reading
	  (lambda ()
	    (should (= (overlay-get (cera--session-spacer cera--active) 'line-spacing) 8))
	    (cera-accept))
	(cera-read nil "note"))))
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (should-not (overlay-get (cera--session-spacer cera--active) 'line-spacing))
	  (cera-accept))
      (cera-read nil "note"))))

(ert-deftest cera-holds-the-current-line-highlight-off-the-field ()
  "The line highlight is off while the field is open and back afterwards."
  (require 'hl-line)
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (hl-line-mode 1)
    (cera-test--reading
	(lambda ()
	  (should-not hl-line-mode)
	  (should (assq 'line-number-current-line face-remapping-alist))
	  (cera-accept))
      (cera-read nil "note"))
    (should hl-line-mode)
    (should-not (assq 'line-number-current-line face-remapping-alist)))
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (let ((global-hl-line-mode t))
      (cera-test--reading
	  (lambda ()
	    (should-not global-hl-line-mode)
	    (cera-accept))
	(cera-read nil "note"))
      (should global-hl-line-mode)
      (should-not (local-variable-p 'global-hl-line-mode))))
  ;; Toggling the buffer's own mode leaves the global one off as a local.
  (dolist (left-off '(nil t))
    (with-temp-buffer
      (insert "alpha\nnext\n")
      (goto-char 2)
      (let ((global-hl-line-mode t)
            (global-hl-line-buffers t))
        (when left-off (setq-local global-hl-line-mode nil))
        (cera-test--reading
	    (lambda ()
	      (should-not (buffer-match-p global-hl-line-buffers (current-buffer)))
	      (cera-accept))
	  (cera-read nil "note"))
        (should (buffer-match-p global-hl-line-buffers (current-buffer)))
        (should-not (local-variable-p 'global-hl-line-buffers))))))

(ert-deftest cera-reads-colours-through-the-buffer-s-face-remapping ()
  "A buffer remapping its faces shows those colours, and the field follows them."
  (with-temp-buffer
    (setq-local face-remapping-alist
                '((default (:background "#101010" :foreground "#eeeeee") default)
                  (line-number (:background "#202020") line-number)))
    (should (equal (cera--background) "#101010"))
    (should (equal (cera--foreground) "#eeeeee"))
    (should (equal (cera--remapped 'line-number :background) "#202020"))
    (should-not (cera--remapped 'fringe :background))
    (should (equal (plist-get (cera--pane-face) :background) "#101010"))))

(ert-deftest cera-keeps-the-point-a-buffer-puts-back-where-it-wants-it ()
  "A buffer holding the point after every command does not hold the field's.
A dashboard repositions the point on `post-command-hook'; the field puts
it back into what is being written, and shows a cursor where the buffer
had hidden one."
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (setq-local cursor-type nil)
    (add-hook 'post-command-hook (lambda () (goto-char (point-min))) 50 t)
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (should (eq cursor-type t))
	  (insert "note")
	  (let ((bounds (cera--field-bounds)))
	    (run-hook-wrapped 'post-command-hook
			      (lambda (function)
				(when (functionp function) (funcall function))
				nil))
	    (should (equal (cera--field-bounds) bounds))
	    (should (= (point) (cdr bounds))))
	  (should (equal (cera-test--input) "note"))
	  (cera-accept))
      (should (equal (cera-read nil "") "note")))
    (should-not cursor-type)
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest cera-follows-the-prefix-the-lines-it-brackets-are-drawn-behind ()
  "A buffer centring its text is followed there, bracket, field and all.
A dashboard puts a display spec in `line-prefix' where another buffer
puts a string; the field is drawn behind the same one, so it stands
under the text it belongs to instead of at the window's edge."
  (let ((centred '(space :align-to (- center 4))))
    (with-temp-buffer
      (insert (propertize "centred\n" 'line-prefix centred))
      (insert "next\n")
      (goto-char 2)
      (cera-test--reading
	  (lambda ()
	    (let ((source (get-char-property 1 'line-prefix))
		  (field (get-char-property (point) 'line-prefix)))
	      (should (equal (get-text-property 0 'display source) centred))
	      (should (string-suffix-p "╭ " source))
	      (should (equal (get-text-property 0 'display field) centred))
	      (should (string-suffix-p "╰ " field)))
	    (cera-accept))
	(should (equal (cera-read nil "note") "note")))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest cera-continues-the-bracket-past-a-line-s-first-character ()
  "Only a line's first character opens its bracket.
A row an overlay string's newline opens, as an annotation hung at the
end of the line does, takes the `line-prefix' where the string hangs, so
that row continues the bracket rather than opening it again."
  (with-temp-buffer
    (insert "source\nnext\n")
    (goto-char 2)
    (cera-test--reading
        (lambda ()
          (should (string-suffix-p "╭ " (get-char-property 1 'line-prefix)))
          (should (string-suffix-p "│ " (get-char-property 7 'line-prefix)))
          (cera-accept))
      (should (equal (cera-read nil "note") "note")))))

(ert-deftest cera-previews-exact-selection-from-its-first-line ()
  "Partial words and multiline selections are previewed before any input."
  (dolist (fixture '(("before words after\nnext\n" (8 . 13)
		      ((8 . 13)) "before words after\nnote\nnext\n" (1))
		     ("first words\nmiddle text\nlast words\nnext\n" (7 . 29)
		      ((7 . 12) (13 . 24) (25 . 29))
		      "first words\nmiddle text\nlast words\nnote\nnext\n" (1 13 25))
		     ("first words\nmiddle text\nlast words\nnext\n" (7 . 25)
		      ((7 . 12) (13 . 24))
		      "first words\nmiddle text\nnote\nlast words\nnext\n" (1 13))))
    (pcase-let ((`(,text ,bounds ,ranges ,expected ,lines) fixture))
      (dolist (reverse '(nil t))
	(with-temp-buffer
	  (insert text)
	  (let ((transient-mark-mode t))
	    (goto-char (if reverse (car bounds) (cdr bounds)))
	    (set-mark (if reverse (cdr bounds) (car bounds)))
	    (setq mark-active t)
	    (cera-test--reading
		(lambda ()
		  (should (equal (buffer-string) expected))
		  (should (equal (cera-test--source-ranges) ranges))
		  (dolist (line lines)
		    (should (equal (get-char-property line 'line-prefix)
				   (if (= line 1) "╭ " "│ "))))
		  (should (equal (get-char-property (point) 'line-prefix) "╰ "))
		  (insert " extra")
		  (should (equal (cera-test--source-ranges) ranges))
		  (cera-accept))
	      (should (equal (cera-read nil "note") "note extra")))
	    (should (equal (buffer-string) text))
	    (should-not (overlays-in (point-min) (point-max)))))))))

(ert-deftest cera-save-restores-source-and-borrowed-state ()
  "A real input region rolls back without touching source, hooks, or undo."
  (dolist (readonly '(nil t))
    (dolist (undo-enabled '(nil t))
      (with-temp-buffer
	(insert (propertize "alpha\nnext\n" 'face 'bold))
	(when undo-enabled
	  (buffer-enable-undo)
	  (insert "last"))
	(goto-char 2)
	(set-mark 4)
	(setq mark-active t)
	(let* ((original (buffer-string))
	       (undo buffer-undo-list)
	       (modified (buffer-modified-p))
	       (existing (list (make-overlay 1 6) (make-overlay 7 (point-max))))
	       (ranges (mapcar (lambda (ov) (cons (overlay-start ov) (overlay-end ov)))
			       existing))
	       (changes 0)
	       (before (lambda (&rest _) (cl-incf changes)))
	       (after (lambda (&rest _) (cl-incf changes))))
	  (setq-local buffer-read-only readonly
		      before-change-functions (list before)
		      after-change-functions (list after))
	  (let ((locals (cera--remember-locals)))
	    (cera-test--reading
		(lambda ()
		  (should (equal (cera-test--input) "initial"))
		  (insert " text\nsecond line")
		  (should (equal (cera-test--input) "initial text\nsecond line"))
		  (should (= (line-number-at-pos
			      (save-excursion (search-forward "next") (point)))
			     4))
		  (cera-accept))
	      (should (equal (cera-read '("initial candidate") "initial")
			     "initial text\nsecond line")))
	    (should (equal locals (cera--remember-locals))))
	  (should (equal-including-properties original (buffer-string)))
	  (should (eq undo buffer-undo-list))
	  (should (eq modified (buffer-modified-p)))
	  (should (= (point) 2))
	  (should (= (mark) 4))
	  (should mark-active)
	  (should (= changes 0))
	  (should (equal ranges
			 (mapcar (lambda (ov) (cons (overlay-start ov) (overlay-end ov)))
				 existing)))
	  (should-not (seq-some (lambda (ov) (overlay-get ov 'cera))
				(overlays-in (point-min) (point-max)))))))))

(ert-deftest cera-cancel-and-error-leave-no-temporary-state ()
  "Both cancellation paths and unexpected errors unwind the full reader."
  (dolist (finish '(cera-cancel keyboard-quit error))
    (with-temp-buffer
      (insert "last line without newline")
      (set-buffer-modified-p nil)
      (goto-char (point-max))
      (let ((source (buffer-string))
	    (locals (cera--remember-locals))
	    outcome)
	(cera-test--reading
	    (lambda ()
	      (insert "discard this")
	      (if (eq finish 'error)
		  (error "Reader failure")
		(funcall finish)))
	  (condition-case nil
	      (cera-read nil)
	    (quit (setq outcome 'quit))
	    (error (setq outcome 'error))))
	(should (eq outcome (if (eq finish 'error) 'error 'quit)))
	(should (equal source (buffer-string)))
	(should (equal locals (cera--remember-locals)))
	(should-not (buffer-modified-p))
	(should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest cera-rejects-document-edits ()
  "The field is the only writable range, including at both empty boundaries."
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (let ((begin (cera--session-begin cera--active))
		(end (cera--session-end cera--active)))
	    (should (= begin end))
	    (insert "abc")
	    (should (equal (cera-test--input) "abc"))
	    (dolist (range (list (cons (1- begin) begin)
				 (cons (point-min) (point-max))))
	      (should-error (delete-region (car range) (cdr range)) :type 'user-error)
	      (cera--pre-command))
	    (goto-char begin)
	    (insert "prefix ")
	    (goto-char end)
	    (insert " suffix")
	    (should (equal (cera-test--input) "prefix abc suffix"))
	    (cera-accept)))
      (should (equal (cera-read nil) "prefix abc suffix")))
    (should (equal (buffer-string) "alpha\nnext\n"))))

(ert-deftest cera-linewise-deletion-clears-the-last-line ()
  "A deletion through the newline closing the field empties its last line.
The newline is the field's own chrome and comes straight back, so a
linewise command works on the last line as it does on the ones above,
and on an empty last line takes that line away.  Nothing may be written
past the newline, and deleting it alone from the end of a line with
text, or from an empty field, is still refused."
  (with-temp-buffer
    (insert "alpha\nnext\n")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (let ((end (cera--session-end cera--active)))
	    (should-error (delete-region end (1+ end)) :type 'user-error)
	    (cera--pre-command)
	    (insert "one\ntwo")
	    (should-error (delete-region end (1+ end)) :type 'user-error)
	    (cera--pre-command)
	    (delete-region (line-beginning-position) (1+ end))
	    (should (equal (cera-test--input) "one\n"))
	    (should (equal (buffer-string) "alpha\none\n\nnext\n"))
	    (should (= (cera--session-tail cera--active) (1+ end)))
	    (delete-region end (1+ end))
	    (should (equal (cera-test--input) "one"))
	    (should (equal (buffer-string) "alpha\none\nnext\n"))
	    (should (= (cera--session-tail cera--active) (1+ end)))
	    (should-error (progn (goto-char (1+ end)) (insert "x"))
			  :type 'user-error)
	    (cera--pre-command)
	    (goto-char end)
	    (insert "\ntwo"))
	  (cera-accept))
      (should (equal (cera-read nil) "one\ntwo")))
    (should (equal (buffer-string) "alpha\nnext\n"))))

(defun cera-test--end-released-edit (&optional depth)
  "Run the command loop's exit of a released field, returning whether it left.
The field's recursive edit runs at DEPTH, one level deeper than the test
does unless given.  Nothing is left behind once every released field has
been let out."
  (prog1 (not (eq (catch 'exit
                    (cl-letf (((symbol-function 'recursion-depth)
                               (lambda () (or depth 1))))
		      (run-hooks 'post-command-hook))
                    'stayed)
                  'stayed))
    (unless cera--released-depths
      (should-not (memq #'cera--exit-released post-command-hook)))))

(defmacro cera-test--with-file-buffer (text &rest body)
  "Run BODY in a buffer visiting a fresh file holding TEXT, bound as `file'."
  (declare (indent 1) (debug (form body)))
  `(let* ((file (make-temp-file "cera-test-"))
          (make-backup-files nil)
          (buffer (progn (with-temp-file file (insert ,text))
                         (find-file-noselect file))))
     (unwind-protect
         (with-current-buffer buffer ,@body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (delete-file file))))

(defun cera-test--file-text (file)
  "Return what FILE holds."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(ert-deftest cera-save-releases-the-field-and-saves-the-document ()
  "Saving cancels the field, keeps the writing, and writes the document.
The field's text is not part of what is saved, and the buffer's other
save hooks run over the document rather than being skipped."
  (cera-test--with-file-buffer "alpha\nnext\n"
    (let ((seen nil))
      (add-hook 'before-save-hook (lambda () (setq seen (buffer-string))) nil t)
      (goto-char (point-max))
      (insert "tail")
      (goto-char 2)
      (let ((locals (cera--remember-locals))
	    (kill-ring nil))
	(cera-test--should-quit
          (cera-test--reading
	      (lambda ()
		(insert "typed")
		(save-buffer)
		(should (equal (buffer-string) "alpha\nnext\ntail"))
		(should (equal seen "alpha\nnext\ntail"))
		(should-not (buffer-modified-p))
		(should (equal (current-kill 0) "typed"))
		(should-not cera--active)
		(should (cera-test--end-released-edit)))
	    (cera-read nil)))
	(should (equal (cera-test--file-text file) "alpha\nnext\ntail"))
	(should (equal locals (cera--remember-locals)))
	(should-not (overlays-in (point-min) (point-max)))
	(should-not cera--open-buffers)))))

(ert-deftest cera-kill-buffer-releases-the-field ()
  "Killing the buffer cancels the field and takes the exit hooks with it."
  (let ((buffer (generate-new-buffer " *cera-kill*")))
    (with-current-buffer buffer
      (insert "source\nnext")
      (goto-char 2)
      (cera-test--should-quit
        (cera-test--reading
	    (lambda ()
	      (insert "typed")
	      (kill-buffer)
	      (should-not (buffer-live-p buffer))
	      (should-not cera--open-buffers)
	      (should-not (memq #'cera--release-all kill-emacs-hook))
	      (should-not (memq #'cera--release-all kill-emacs-query-functions))
	      (should (cera-test--end-released-edit)))
	  (cera-read nil))))))

(ert-deftest cera-major-mode-change-and-revert-release-the-field ()
  "Changing the major mode or reverting cancels the field first."
  (dolist (command '(fundamental-mode revert))
    (cera-test--with-file-buffer "alpha\nnext\n"
      (goto-char 2)
      (let ((locals (cera--remember-locals)))
	(cera-test--should-quit
          (cera-test--reading
	      (lambda ()
		(insert "typed")
		(if (eq command 'revert) (revert-buffer t t) (funcall command))
		(should (equal (buffer-string) "alpha\nnext\n"))
		(should-not cera--active)
		(should (cera-test--end-released-edit)))
	    (cera-read nil)))
	(should (equal locals (cera--remember-locals)))
	(should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest cera-kill-emacs-hooks-release-every-open-field ()
  "Emacs exiting cancels every field open anywhere, before saving anything."
  (let ((first (generate-new-buffer " *cera-first*"))
	(second (generate-new-buffer " *cera-second*")))
    (unwind-protect
	(progn
	  (dolist (buffer (list first second))
	    (with-current-buffer buffer (insert "source\nnext") (goto-char 2)))
	  (with-current-buffer first
	    (cera-test--should-quit
              (cera-test--reading
		  (lambda ()
		    (insert "one")
		    (with-current-buffer second
		      (cera-test--should-quit
                        (cl-letf (((symbol-function 'recursion-depth) (lambda () 1)))
			  (cera-test--reading
			      (lambda ()
				(insert "two")
				(should (equal (length cera--open-buffers) 2))
				(should (memq #'cera--release-all kill-emacs-hook))
				(should (run-hook-with-args-until-failure
					 'kill-emacs-query-functions))
				(dolist (buffer (list first second))
				  (with-current-buffer buffer
				    (should (equal (buffer-string) "source\nnext"))
				    (should-not cera--active)))
				(should-not cera--open-buffers)
				(should (cera-test--end-released-edit 2)))
			    (cera-read nil)))))
		    (should (cera-test--end-released-edit 1))
		    (should-not cera--released-depths))
		(cera-read nil)))))
      (kill-buffer first)
      (kill-buffer second))))

(ert-deftest cera-field-never-shows-the-buffer-modified ()
  "The field's text leaves the modified flag as it was when it opened."
  (dolist (modified '(nil t))
    (with-temp-buffer
      (insert "source\nnext")
      (set-buffer-modified-p modified)
      (goto-char 2)
      (cera-test--reading
	  (lambda ()
	    (should (eq (buffer-modified-p) modified))
	    (insert "typed")
	    (should (eq (buffer-modified-p) modified))
	    (cera-accept))
	(should (equal (cera-read nil) "typed")))
      (should (eq (buffer-modified-p) modified)))))

(ert-deftest cera-field-takes-no-lock-file ()
  "Writing into the field does not lock the file the buffer visits."
  (cera-test--with-file-buffer "alpha\nnext\n"
    (setq-local create-lockfiles t)
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (insert "typed")
	  (should-not (file-locked-p file))
	  (cera-accept))
      (should (equal (cera-read nil) "typed")))
    (should (eq create-lockfiles t))))

(ert-deftest cera-indirect-field-protects-the-base-buffer ()
  "Saving the base of an indirect field buffer writes the document alone."
  (cera-test--with-file-buffer "alpha\nnext\n"
    (auto-save-mode 1)
    (let ((base (current-buffer))
          (indirect (clone-indirect-buffer " *cera-indirect*" nil)))
      (goto-char (point-max))
      (insert "tail")
      (unwind-protect
	  (with-current-buffer indirect
	    (goto-char 2)
	    (cera-test--should-quit
              (cera-test--reading
		  (lambda ()
		    (insert "typed")
		    (should-not (with-current-buffer base buffer-auto-save-file-name))
		    (with-current-buffer base (save-buffer))
		    (should (equal (buffer-string) "alpha\nnext\ntail"))
		    (should-not cera--active)
		    (should (cera-test--end-released-edit)))
		(cera-read nil)))
	    (should (equal (cera-test--file-text file) "alpha\nnext\ntail"))
	    (should (with-current-buffer base
		      (and buffer-auto-save-file-name
			   (not (memq #'cera--release before-save-hook))))))
	(kill-buffer indirect)))))

(ert-deftest cera-preserves-narrowing-and-indirect-source ()
  "A narrowed indirect source gets its original text and restriction back."
  (with-temp-buffer
    (insert "outside\nalpha\nnext\noutside")
    (let* ((base (current-buffer))
	   (source (buffer-string))
	   (indirect (clone-indirect-buffer " *cera-inline-test*" nil)))
      (unwind-protect
	  (with-current-buffer indirect
	    (narrow-to-region 9 20)
	    (goto-char 10)
	    (let ((undo buffer-undo-list))
	      (cera-test--reading
		  (lambda () (insert "note") (cera-accept))
		(should (equal (cera-read nil) "note")))
	      (should (eq undo buffer-undo-list)))
	    (should (= (point-min) 9))
	    (should (= (point-max) 20))
	    (should (= (point) 10))
	    (should (equal (with-current-buffer base (buffer-string)) source)))
	(kill-buffer indirect)))))

(ert-deftest cera-capf-honors-table-protocol-and-input-bounds ()
  "Completion keeps its category and affixes and never includes the chrome."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (let* ((annotation (lambda (_) "  ask for clarification"))
	   (table (lambda (string predicate action)
		    (if (eq action 'metadata)
			`(metadata (category . cera-field)
				   (annotation-function . ,annotation))
		      (complete-with-action action '("Question" "Suggestion")
					    string predicate)))))
      (cera-test--reading
	  (lambda ()
	    (pcase-let ((`(,begin ,end ,collection . ,properties) (cera--capf)))
	      (should (equal (buffer-substring-no-properties begin end) "Que"))
	      (should (eq (plist-get properties :exclusive) 'no))
	      (should (equal (all-completions "Que" collection) '("Question")))
	      (should (eq (completion-metadata-get
			   (completion-metadata "" collection nil) 'annotation-function)
			  annotation))
	      (goto-char (1- begin))
	      (should-not (cera--capf))
	      (goto-char end))
	    (cera-accept))
	(should (equal (cera-read table "Que") "Que"))))))

(ert-deftest cera-input-undo-cannot-consume-document-history ()
  "Undoing input and a rejected undo at the field boundary still roll back."
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "source\nnext")
    (undo-boundary)
    (let ((undo buffer-undo-list)
	  (source (buffer-string)))
      (goto-char 2)
      (cera-test--reading
	  (lambda ()
	    (insert "draft")
	    (undo-boundary)
	    (let ((last-command nil)) (undo-only 1))
	    (should (equal (cera-test--input) ""))
	    (let ((last-command 'undo))
	      (should-error (undo-only 1) :type 'user-error))
	    (cera--pre-command)
	    (insert "saved")
	    (cera-accept))
	(should (equal (cera-read nil) "saved")))
      (should (eq undo buffer-undo-list))
      (should (equal source (buffer-string))))))

(ert-deftest cera-preserves-editing-maps-hooks-and-escape-prefix ()
  "Local editing keys and command hooks continue to run during input."
  (save-window-excursion
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (insert "source\nnext")
      (goto-char 2)
      (let ((before 0) (after 0) result)
	(local-set-key (kbd "C-h") #'delete-backward-char)
	(local-set-key (kbd "M-!") #'backward-char)
	(add-hook 'pre-command-hook (lambda () (cl-incf before)) nil t)
	(add-hook 'post-command-hook (lambda () (cl-incf after)) nil t)
	(local-set-key [f5]
		       (lambda () (interactive)
			 (setq result (cera-read nil))))
	(execute-kbd-macro [f5 ?a ?b ?\C-h ?c ?\M-! ?x return])
	(should (equal result "axc"))
	(should (> before 5))
	(should (> after 5))
	(should (equal (buffer-string) "source\nnext"))))))

(ert-deftest cera-keyboard-accepts-multiline-input ()
  "The actual recursive command loop supports typing, newlines, and RET."
  (save-window-excursion
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (insert "source\nnext\n")
      (goto-char 2)
      (let (result)
	(local-set-key [f5]
		       (lambda () (interactive)
			 (setq result (cera-read nil))))
	(execute-kbd-macro [f5 ?f ?i ?r ?s ?t ?\C-j ?l ?i ?n ?e return])
	(should (equal result "first\nline"))
	(should (equal (buffer-string) "source\nnext\n"))
	(should (= (point) 2))))))


(ert-deftest cera-keeps-room-below-the-field-while-completing ()
  "The field holds room for the popup exactly while completion is in region.
The room follows `completion-in-region-mode', so it is asked for by any
in-buffer completion frontend and given back the moment completion ends."
  (save-window-excursion
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (insert "source\nnext")
      (goto-char 2)
      (let ((completion-in-region-mode-predicate #'always))
	(cera-test--reading
	    (lambda ()
	      (setq-local cera-completion-space 6)
	      (should (equal (buffer-string) "source\nWhat\nnext"))
	      (should-not (overlay-get (cera--session-spacer cera--active)
				       'after-string))
	      (completion-in-region-mode 1)
	      (should (equal (overlay-get (cera--session-spacer cera--active)
					  'after-string)
			     (make-string 6 ?\n)))
	      (should (equal (buffer-string) "source\nWhat\nnext"))
	      (completion-in-region-mode -1)
	      (should-not (overlay-get (cera--session-spacer cera--active)
				       'after-string))
	      (cera-accept))
	  (should (equal (cera-read '("What next?" "What now?") "What")
			 "What")))))))


(ert-deftest cera-no-source-face-marks-nothing-and-connects-anyway ()
  "A nil source face leaves the region unmarked, the field connected.
Marking the source is the consumer's to do its own way, but where the
field came from is the reader's to show."
  (with-temp-buffer
    (insert "alpha beta\nnext\n")
    (goto-char 1)
    (let ((transient-mark-mode t))
      (goto-char 6)
      (set-mark 1)
      (setq mark-active t)
      (cera-test--reading
	  (lambda ()
	    (should-not (cera-test--source-ranges))
	    (should (string= (get-char-property 1 'line-prefix) "╭ "))
	    (cera-accept))
	(should (equal (cera-read nil "note" nil nil) "note"))))))

(defun cera-test--field-prefixes ()
  "Return the line prefix of every line of the active field."
  (let ((bounds (cera--field-bounds)))
    (save-excursion
      (goto-char (car bounds))
      (cl-loop collect (get-char-property (point) 'line-prefix)
               while (< (line-end-position) (cdr bounds))
               do (forward-line)))))

(defun cera-test--alignments (prefix)
  "Return the columns the stretching spaces of PREFIX reach to."
  (cl-loop for index below (length prefix)
           for display = (get-text-property index 'display prefix)
           when (eq (car-safe display) 'space)
           collect (plist-get (cdr display) :align-to)))

(ert-deftest cera-input-prefix-is-drawn-in-front-of-the-input ()
  "The field carries no prefix until one is set, then aligns behind it.
The closing bracket carries the prefix and resumes at the column kept
for it, however wide the display draws it, and the lines above the input
reach the column the input starts at."
  (dolist (fixture '((nil 2 "one" ("╰ ") (()))
		     (nil 2 "one\ntwo" ("│ " "╰ ") (() ()))
		     ("*" 2 "one" ("╰ * ─  ") ((4)))
		     ("ab" 2 "one" ("╰ ab ─  ") ((4)))
		     ("*" 0 "one" ("╰ * ─  ") ((2)))
		     ("*" 5 "one" ("╰ * ─  ") ((7)))
		     ("*" 2 "one\ntwo" ("│   " "╰ * ─  ") ((6) (4)))
		     ("*" 2 "one\ntwo\nthree"
		      ("│   " "│   " "╰ * ─  ") ((6) (6) (4)))))
    (pcase-let ((`(,prefix ,width ,initial ,drawn ,alignments) fixture))
      (with-temp-buffer
	(insert "source\nnext")
	(goto-char 2)
	(let ((cera-input-prefix prefix)
	      (cera-input-prefix-width width))
	  (cera-test--reading
	      (lambda ()
		(let ((prefixes (cera-test--field-prefixes)))
		  (should (equal prefixes drawn))
		  (should (equal (mapcar #'cera-test--alignments prefixes)
				 alignments))
		  (dolist (drawn prefixes)
		    (should (equal (get-text-property (1- (length drawn)) 'face drawn)
				   (cera--body-face)))))
		(cera-accept))
	    (should (equal (cera-read nil initial) initial))))
	(should (equal (buffer-string) "source\nnext"))
	(should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest cera-indent-moves-the-bracket-into-the-source-indentation ()
  "The bracket is held off to the indent and takes the source's own away.
The lines it opens keep their text where the indentation had put it, and
the field's own lines and the column the input starts at follow along."
  (with-temp-buffer
    (insert "      source\n  second\nnext")
    (goto-char 8)
    (let ((cera-indent 4)
	  (cera-input-prefix "*")
	  (cera-input-prefix-width 2))
      (cera-test--reading
	  (lambda ()
	    (should (equal (cera-test--field-prefixes) '(" ╰ * ─  ")))
	    (should (equal (cera-test--alignments
			    (car (cera-test--field-prefixes)))
			   '(4 8)))
	    (should (equal (cera-test--alignments
			    (get-char-property 1 'line-prefix))
			   '(4)))
	    (should (equal (get-char-property 1 'display) ""))
	    (cera-accept))
	(should (equal (cera-read nil "one") "one"))))
    (should (equal (buffer-string) "      source\n  second\nnext"))
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest cera-indent-defaults-to-hanging-the-bracket-off-the-edge ()
  "Without an indent the bracket keeps the left edge and no text is hidden."
  (with-temp-buffer
    (insert "      source\nnext")
    (goto-char 8)
    (cera-test--reading
	(lambda ()
	  (should (equal (cera-test--field-prefixes) '("╰ ")))
	  (should (equal (get-char-property 1 'line-prefix) "╭ "))
	  (should-not (get-char-property 1 'display))
	  (cera-accept))
      (should (equal (cera-read nil "one") "one")))))

(ert-deftest cera-recall-writes-a-table-entry-the-minibuffer-chose ()
  "C-r reads the table in the minibuffer and puts the entry in the field.
The table is offered when it is asked for rather than drawn over the
text as it is written: its prefix counts as too short for a frontend
that completes on its own."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (should (equal (plist-get (nthcdr 3 (cera--capf)) :company-prefix-length) 0))
	  (should (eq (keymap-lookup cera-mode-map "C-r") #'cera-recall))
	  (cl-letf (((symbol-function 'completing-read)
		     (lambda (_prompt table &rest _)
		       (should (equal table '("earlier" "older")))
		       "older")))
	    (cera-recall))
	  (should (equal (cera-test--input) "older"))
	  (cera-accept))
      (should (equal (cera-read '("earlier" "older") "draft") "older")))
    (should (equal (buffer-string) "source\nnext"))
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest cera-recall-needs-a-field-and-a-table ()
  "Recall outside a field, or in one opened with nothing, says so."
  (with-temp-buffer
    (should-error (cera-recall) :type 'user-error)
    (insert "source\nnext")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (should-error (cera-recall) :type 'user-error)
	  (cera-accept))
      (should (equal (cera-read nil "draft") "draft")))))

(ert-deftest cera-input-prefix-may-be-computed ()
  "A function standing in for the prefix is called to draw it."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (let ((cera-input-prefix (lambda () (propertize ">" 'face 'cera-border))))
      (cera-test--reading
	  (lambda ()
	    (should (equal (cera-test--field-prefixes) '("╰ > ─  ")))
	    (cera-accept))
	(should (equal (cera-read nil "one") "one"))))))

(ert-deftest cera-abort-key-dismisses-the-field ()
  "C-c C-k discards the field, pairing with C-c C-c accepting it."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (cera-test--reading
	(lambda ()
	  (should (eq (key-binding (kbd "C-c C-c")) #'cera-accept))
	  (should (eq (key-binding (kbd "C-c C-k")) #'cera-cancel))
	  (insert "typed and abandoned")
	  (call-interactively (key-binding (kbd "C-c C-k"))))
      (condition-case nil (cera-read nil "") (quit nil)))
    (should (equal (buffer-string) "source\nnext"))
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest cera-stack-validates-before-changing-the-document ()
  "A stack has unique ids and exactly one writable, unbounded pane."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (let ((text (buffer-string)) (undo buffer-undo-list))
      (dolist (panes
	       (list nil
		     (list (cera-pane :id 'a :kind 'readonly :text "context"))
		     (list (cera-pane :id 'a :kind 'input)
			   (cera-pane :id 'b :kind 'input))
		     (list (cera-pane :id 'a :kind 'input)
			   (cera-pane :id 'a :kind 'readonly :text "context"))
		     (list (cera-pane :id 'a :kind 'input :bounds '(1 . 3)))
		     (list (cera-pane :id 'a :kind 'input :bracket 'maybe))
		     (list (cera-pane :id 'a :kind 'input :prefix-position 'left))
		     (list (cera-pane :id 'a :kind 'input)
			   (cera-pane :id 'b :kind 'readonly :text "x"
				      :bounds '(1 . 3)))))
	(should-error (cera-read-stack panes nil) :type 'user-error)
	(should (equal (buffer-string) text))
	(should (eq buffer-undo-list undo))
	(should (= (point) 2))
	(should-not cera--active)))))

(ert-deftest cera-stack-update-is-display-only-and-ordered ()
  "Updating context cannot alter the draft, point, undo or completion."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (let* ((map (make-sparse-keymap))
	   (cera-session-keymap map)
	   (cera-read-context-function
	    (lambda (panes)
	      (append (list (cera-pane :id 'first :kind 'readonly :text "FIRST")
			    (cera-pane :id 'second :kind 'readonly :text "SECOND"))
		      panes)))
	   (started nil)
	   (cera-session-start-hook
	    (list (lambda (_session) (setq started (current-buffer))))))
      (keymap-set map "C-c C-v" #'ignore)
      (cera-test--reading
	  (lambda ()
	    (should (eq started (current-buffer)))
	    (should (eq (key-binding (kbd "C-c C-v")) #'ignore))
	    (should-not (string-match-p "FIRST\\|SECOND" (buffer-string)))
	    (let ((shown (mapconcat
			  (lambda (o) (or (overlay-get o 'before-string) ""))
			  (append (car (overlay-lists)) (cdr (overlay-lists))) "")))
	      ;; Each pane closes on its own row, so SECOND follows the
	      ;; first pane's rows rather than its text line.
	      (should (string-match-p "FIRST" shown))
	      (should (< (string-match "FIRST" shown)
	                 (string-match "SECOND" shown))))
	    (goto-char (1+ (car (cera--field-bounds))))
	    (let ((position (point)) (undo buffer-undo-list)
		  (modified (buffer-modified-p))
		  (capf (cera--capf))
		  (completion-in-region-mode t)
		  (input-overlays (copy-sequence (cera--session-overlays cera--active))))
	      (should (cera-update-pane 'first "UPDATED\nCONTEXT"))
	      (should (= (point) position))
	      (should (equal (cera-test--input) "draft"))
	      (should (eq buffer-undo-list undo))
	      (should (eq (buffer-modified-p) modified))
	      (should completion-in-region-mode)
	      (should (equal (cera--capf) capf))
	      (should (equal (cera--session-overlays cera--active) input-overlays))
	      (should-error (cera-update-pane 'missing "x") :type 'user-error))
	    (cera-accept))
	(should (equal (cera-read '("draft") "draft") "draft"))))
    (should (equal (buffer-string) "source\nnext"))
    (should-error (cera-update-pane 'first "late") :type 'user-error)
    (should-not (overlays-in (point-min) (point-max)))))

(ert-deftest cera-empty-supplied-panes-hide-and-restore ()
  "Empty context occupies no rows, bracketed or not, including after updates."
  (dolist (bracket '(t nil))
    (save-window-excursion
      (with-temp-buffer
        (insert "source\nnext")
        (goto-char 2)
        (set-window-buffer (selected-window) (current-buffer))
        (let ((cera-indent 0)
              (stride (if bracket 2 1)))
          (cera-test--reading
              (lambda ()
                (should-not (cera--session-static-overlays cera--active))
                (goto-char (1+ (car (cera--field-bounds))))
                (let ((position (point)) (undo buffer-undo-list)
                      (text (buffer-string)) (modified (buffer-modified-p))
                      (capf (cera--capf)) (completion-in-region-mode t)
                      (input-overlays (cera--session-overlays cera--active)))
                  (dolist (step '((first "FIRST" "FIRST")
                                  (second "SECOND" "FIRST\nSECOND")
                                  (first "" "SECOND")
                                  (second "" "")
                                  (first "AGAIN" "AGAIN")
                                  (first "" "")))
                    (pcase-let ((`(,id ,replacement ,expected) step))
                      (should (cera-update-pane id replacement))
                      (let* ((overlays (cera--session-static-overlays cera--active))
                             (shown (mapconcat
                                     (lambda (o) (or (overlay-get o 'before-string) ""))
                                     (reverse overlays) ""))
                             (rows (split-string shown "\n" t))
                             (lines (split-string expected "\n")))
                        (if (string-empty-p expected)
                            (should-not overlays)
                          (should (= (length rows) (* stride (length lines))))
                          (cl-loop for content in lines
                                   for index from 0 by stride
                                   do (should (string-match-p content (nth index rows)))))))
                    (should (= (point) position))
                    (should (equal (buffer-string) text))
                    (should (eq buffer-undo-list undo))
                    (should (eq (buffer-modified-p) modified))
                    (should completion-in-region-mode)
                    (should (equal (cera--capf) capf))
                    (should (eq (cera--session-overlays cera--active) input-overlays))))
                (cera-accept))
            (should (equal
                     (cera-read-stack
                      (list (cera-pane :id 'first :kind 'readonly :text ""
                                       :bracket bracket :prefix "CONTEXT")
                            (cera-pane :id 'second :kind 'readonly :text ""
                                       :bracket bracket)
                            (cera-pane :id 'input :kind 'input :text "draft"))
                      '("draft"))
                     "draft"))))))))

(ert-deftest cera-empty-context-keeps-bounded-and-input-panes ()
  "Empty supplied context does not hide bounded panes or empty input."
  (save-window-excursion
    (with-temp-buffer
      (insert "source\nnext")
      (goto-char 2)
      (set-window-buffer (selected-window) (current-buffer))
      (cera-test--reading
          (lambda ()
            (should (get-char-property 1 'line-prefix))
            (should (get-char-property (car (cera--field-bounds)) 'line-prefix))
            (should-not (cl-some (lambda (o) (overlay-get o 'before-string))
                                 (cera--session-static-overlays cera--active)))
            (cera-update-pane 'context "shown")
            (cera-update-pane 'context "")
            (should (get-char-property 1 'line-prefix))
            (should (get-char-property (car (cera--field-bounds)) 'line-prefix))
            (cera-accept))
        (should (equal
                 (cera-read-stack
                  (list (cera-pane :id 'bounded :kind 'readonly :bounds '(1 . 1))
                        (cera-pane :id 'context :kind 'readonly :text "")
                        (cera-pane :id 'input :kind 'input :text "")) nil)
                 ""))))))

(ert-deftest cera-update-survives-a-repaint-taking-the-closing-newline ()
  "A field whose closing newline a terminal repainted away is still redrawn.
A terminal rewrites its rows without modification hooks, and the field's
end is left on the end of the buffer."
  (save-window-excursion
    (with-temp-buffer
      (insert "row\nprompt")
      (set-window-buffer (selected-window) (current-buffer))
      (cera-test--reading
          (lambda ()
            (let ((inhibit-modification-hooks t))
              (delete-region (cera--session-end cera--active) (point-max)))
            (should (= (cera--session-end cera--active) (point-max)))
            (let ((made 0)
                  (make (symbol-function 'make-overlay)))
              (cl-letf (((symbol-function 'make-overlay)
                         (lambda (&rest arguments)
                           (when (> (cl-incf made) 1000)
                             (error "Drawing the field does not end"))
                           (apply make arguments))))
                (should (cera-update-pane 'status "status"))))
            (cera-accept))
        (should (equal
                 (cera-read-stack
                  (list (cera-pane :id 'input :kind 'input :text "draft")
                        (cera-pane :id 'status :kind 'readonly :text ""
                                   :bracket nil :align 'input))
                  nil)
                 "draft"))))))

(ert-deftest cera-single-line-context-keeps-its-lower-corner ()
  "Separate one-line panes each retain a lower corner, with or without labels."
  (dolist (position '(top bottom))
    (with-temp-buffer
      (insert "source\nnext")
      (goto-char 2)
      (cera-test--reading
          (lambda ()
            (let* ((shown (overlay-get
                           (car (cera--session-static-overlays cera--active))
                           'before-string))
                   (rows (split-string shown "\n" t))
                   (corners '("╭" "╰" "╭" "╰")))
              (should (= (length rows) (length corners)))
              (cl-mapc (lambda (row corner)
                         (should (string-prefix-p corner row)))
                       rows corners)
              (should (string-match-p "FIRST" (car rows)))
              (should (string-match-p "SECOND" (nth 2 rows)))
              (should (string-prefix-p "╰" (get-char-property
                                              (car (cera--field-bounds)) 'line-prefix))))
            (cera-accept))
        (cera-read-stack
         (list (cera-pane :id 'first :kind 'readonly :text "FIRST"
                          :prefix (and (eq position 'top) "A")
                          :prefix-position position)
               (cera-pane :id 'second :kind 'readonly :text "SECOND"
                          :prefix (and (eq position 'top) "B")
                          :prefix-position position)
               (cera-pane :id 'input :kind 'input)) nil)))))

(ert-deftest cera-pane-layout-mirrors-endpoints-without-empty-icon-space ()
  "Prefix endpoints work for input and virtual panes."
  (dolist (position '(top bottom))
    (dolist (prefix '(nil "*"))
      (with-temp-buffer
	(insert "source\nnext")
	(goto-char 2)
	(cera-test--reading
	    (lambda ()
	      (let* ((begin (car (cera--field-bounds)))
		     (end (cdr (cera--field-bounds)))
		     (first (get-char-property begin 'line-prefix))
		     (last (get-char-property end 'line-prefix))
		     (drawn (if (eq position 'top) first last)))
		(should (string-match-p (if (eq position 'top) "╭" "╰") drawn))
		(if prefix
		    (should (string-match-p "\\*" drawn))
		  (should (= (string-width drawn) 2)))
		(should (equal (cera-test--input) "one\ntwo")))
	      (should-error (cera-update-pane 'input "x") :type 'user-error)
	      (cera-accept))
	  (should
	   (equal (cera-read-stack
		   (list (cera-pane :id 'context :kind 'readonly :text "context"
				    :prefix prefix :prefix-position position)
			 (cera-pane :id 'input :kind 'input :text "one\ntwo"
				    :prefix prefix :prefix-position position))
		   nil)
		  "one\ntwo")))))))

(ert-deftest cera-stack-keeps-bounded-panes-in-document-order ()
  "Bounds on either side of the input track their original document text."
  (with-temp-buffer
    (insert "before\nafter\n")
    (goto-char 2)
    (let* ((before (cera-pane :id 'before :kind 'readonly :bounds '(1 . 7)
                              :face 'bold :prefix "B" :prefix-position 'top))
           (after (cera-pane :id 'after :kind 'readonly :bounds '(8 . 13)
                             :face 'italic :prefix "A"))
           (panes (list before (cera-pane :id 'input :kind 'input :text "draft")
                        (cera-pane :id 'virtual :kind 'readonly :text "VIRTUAL") after
                        (cera-pane :id 'trailing :kind 'readonly :text "TRAILING"))))
      (cera-test--reading
          (lambda ()
            (should (equal (buffer-string) "before\ndraft\nafter\n"))
            (should (eq (get-char-property 1 'face) 'bold))
            (should (eq (get-char-property 14 'face) 'italic))
            (let ((overlay (cl-find-if
                            (lambda (o) (let ((text (overlay-get o 'before-string)))
                                          (and text (string-match-p "TRAILING" text))))
                            (cera--session-static-overlays cera--active))))
              (should (= (overlay-start overlay) (1- (point-max)))))
            (should-error (cera-update-pane 'before "replacement") :type 'user-error)
            (insert " more")
            (should (eq (get-char-property 19 'face) 'italic))
            (should (cera-update-pane 'virtual "CHANGED"))
            (should (equal (cera-pane-bounds before) '(1 . 7)))
            (should (equal (cera-pane-bounds after) '(8 . 13)))
            (cera-accept))
        (should (equal (cera-read-stack panes nil) "draft more"))))
    (should (equal (buffer-string) "before\nafter\n"))))

(ert-deftest cera-unbracketed-panes-show-their-text-alone ()
  "A pane without a bracket draws its rows in its face and nothing else."
  (save-window-excursion
    (with-temp-buffer
      (insert "source\nnext\n")
      (goto-char 2)
      (set-window-buffer (selected-window) (current-buffer))
      (cera-test--reading
          (lambda ()
            (let* ((overlay (cl-find-if
                             (lambda (o) (overlay-get o 'before-string))
                             (cera--session-static-overlays cera--active)))
                   (shown (overlay-get overlay 'before-string))
                   (rows (split-string shown "\n" t)))
              (should (equal rows '("short" "rows")))
              (should (equal (get-text-property 0 'face (car rows))
                             (list 'bold (cera--pane-face))))
              (should-not (string-match-p "[╭╰│╮╯]" shown)))
            (cera-accept))
        (should (equal
                 (cera-read-stack
                  (list (cera-pane :id 'context :kind 'readonly :text "short\nrows"
                                   :bracket nil :face 'bold)
                        (cera-pane :id 'input :kind 'input :text "draft"))
                  nil)
                 "draft"))))))

(ert-deftest cera-stack-wraps-for-each-window-and-reflows-on-resize ()
  "Virtual rows respect each window's width without inheriting source prefixes."
  (save-window-excursion
    (with-temp-buffer
      (insert "source\nnext\n")
      (goto-char 2)
      (set-window-buffer (selected-window) (current-buffer))
      (let* ((first (selected-window))
             (second (split-window-right 24))
             (text (make-string 100 ?x)))
        (set-window-buffer second (current-buffer))
        (cera-test--reading
            (lambda ()
              (let ((draft (cera-test--input)) (position (point))
                    (undo buffer-undo-list)
                    (input-overlays (cera--session-overlays cera--active))
                    counts)
                (dolist (window (list first second))
                  (let* ((overlay (cl-find-if
                                   (lambda (o) (and (eq (overlay-get o 'window) window)
                                                    (overlay-get o 'before-string)))
                                   (cera--session-static-overlays cera--active)))
                         (shown (overlay-get overlay 'before-string))
                         (rows (split-string shown "\n" t)))
                    (push (length rows) counts)
                    (should (equal (get-text-property 0 'line-prefix shown) nil))
                    (should (equal (get-text-property 1 'line-prefix shown) ""))
                    (should (equal (get-text-property 1 'wrap-prefix shown) ""))
                    (should (string-prefix-p "╭" (car rows)))
                    (should (string-prefix-p "╰" (car (last rows))))
                    (dolist (row rows)
                      (should (<= (string-width row) (window-body-width window))))))
                (should (> (cadr counts) (car counts)))
                (window-resize first 8 t)
                (run-hooks 'window-configuration-change-hook)
                (let* ((overlay (cl-find-if
                                 (lambda (o) (and (eq (overlay-get o 'window) first)
                                                  (overlay-get o 'before-string)))
                                 (cera--session-static-overlays cera--active)))
                       (shown (overlay-get overlay 'before-string)))
                  (should (< (length (split-string shown "\n" t)) (cadr counts))))
                (should (= (point) position))
                (should (equal (cera-test--input) draft))
                (should (eq buffer-undo-list undo))
                (should (eq (cera--session-overlays cera--active) input-overlays)))
              (cera-accept))
          (should (equal
                   (cera-read-stack
                    (list (cera-pane :id 'context :kind 'readonly :text text)
                          (cera-pane :id 'input :kind 'input :text "draft")) nil)
                   "draft")))))))

(ert-deftest cera-input-closes-on-its-final-row ()
  "Wrapped input closes on its last row and has bounded redraw work."
  (save-window-excursion
    (with-temp-buffer
      (insert "source\nnext\n")
      (goto-char 2)
      (set-window-buffer (selected-window) (current-buffer))
      (split-window-right 30)
      (cera-test--reading
          (lambda ()
            (let ((begin (car (cera--field-bounds)))
                  (noninteractive nil))
              (cera--draw)
              (should (string-match-p
                       "╰" (get-char-property begin 'line-prefix))))
            (insert "\nsecond")
            (cera--draw)
            (insert "x")
            (let ((short (cera-test--draw-allocations))
                  (static (cera--session-static-overlays cera--active)))
              (dotimes (_ 100) (insert "\nanother row"))
              (cera--draw)
              (insert "x")
              (should (= short (cera-test--draw-allocations)))
              (should (eq static (cera--session-static-overlays cera--active))))
            (cera-accept))
        (cera-read-stack
         (list (cera-pane :id 'input :kind 'input
                          :prefix "*" :text (make-string 100 ?x))) nil)))))

(ert-deftest cera-input-lines-carry-no-line-numbers ()
  "The field's own lines are left out of the line numbers, the source's are not."
  (with-temp-buffer
    (insert "source\nnext\n")
    (goto-char 2)
    (cera-test--reading
        (lambda ()
          (insert "\nsecond\nthird")
          (let ((bounds (cera--field-bounds)))
            (save-excursion
              (goto-char (car bounds))
              (while (< (point) (cdr bounds))
                (should (get-char-property (line-beginning-position)
                                           'display-line-numbers-disable))
                (forward-line 1))))
          (should-not (get-char-property (point-min) 'display-line-numbers-disable))
          (cera-accept))
      (should (equal (cera-read nil "first") "first\nsecond\nthird")))
    (should (equal (buffer-string) "source\nnext\n"))))

(ert-deftest cera-leaves-the-field-uncoloured-by-the-buffer-s-language ()
  "The field holds prose, so the surrounding language must not colour it."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a comment\n")
    (font-lock-mode 1)
    (goto-char (point-max))
    (cera-test--reading
        (lambda ()
          (insert ";; not a comment, prose\n(defun nor-code ())")
          (let ((bounds (cera--field-bounds)))
            (font-lock-fontify-region (point-min) (point-max))
            (should-not (text-property-not-all (car bounds) (cdr bounds) 'face nil))
            (should (eq (get-text-property 6 'face) 'font-lock-comment-face)))
          (cera-accept))
      (should (string-prefix-p ";; not a comment" (cera-read nil ""))))
    ;; The buffer colours its own text again once the field is gone.
    (font-lock-fontify-region (point-min) (point-max))
    (should (eq (get-text-property 6 'face) 'font-lock-comment-face))))

(ert-deftest cera-a-fontifier-colours-the-field-and-nothing-else ()
  "A consumer may colour the field itself, as prose rather than code."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a comment\n")
    (font-lock-mode 1)
    (goto-char (point-max))
    (let ((cera-input-fontifier
           (lambda (begin end)
             (put-text-property begin (min end (+ begin 4)) 'face 'bold))))
      (cera-test--reading
          (lambda ()
            (insert "**bold** rest")
            (font-lock-fontify-region (point-min) (point-max))
            (let* ((bounds (cera--field-bounds))
                   (body (car (last (get-text-property (car bounds) 'face)))))
              ;; The field's own face stays under what the fontifier put on,
              ;; where an overlay would have covered it over.
              (should (equal (get-text-property (car bounds) 'face)
                             (list 'bold body)))
              (should (equal (get-text-property (+ 6 (car bounds)) 'face)
                             (list body)))
              (should-not (cl-find-if (lambda (overlay) (overlay-get overlay 'face))
                                      (overlays-at (car bounds))))
              (should (eq (get-text-property 6 'face) 'font-lock-comment-face)))
            (cera-accept))
        (should (equal (cera-read nil "") "**bold** rest"))))))

(ert-deftest cera-asks-for-the-field-to-be-coloured-when-it-opens ()
  "The field goes in without modification hooks, so nothing else asks."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a comment\n")
    (font-lock-mode 1)
    (put-text-property (point-min) (point-max) 'fontified t)
    (goto-char (point-max))
    (cera-test--reading
        (lambda ()
          (let ((bounds (cera--field-bounds)))
            (should (equal (text-property-not-all (car bounds) (cdr bounds)
                                                  'fontified nil)
                           nil))
            ;; What the buffer had coloured already is left as it was.
            (should (get-text-property 6 'fontified)))
          (cera-accept))
      (should (equal (cera-read nil "already written") "already written")))))

(ert-deftest cera-colours-the-field-as-soon-as-it-is-drawn ()
  "The display is never asked to colour the field, so drawing must."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a comment\n")
    (font-lock-mode 1)
    (goto-char (point-max))
    (let ((cera-input-fontifier
           (lambda (begin end)
             (put-text-property begin (min end (+ begin 4)) 'face 'bold))))
      (cera-test--reading
          (lambda ()
            ;; No fontification pass has run, and the field is coloured anyway.
            (let ((bounds (cera--field-bounds)))
              (should (equal (get-text-property (car bounds) 'face)
                             (list 'bold (cera--body-face)))))
            (insert "more")
            (let ((bounds (cera--field-bounds)))
              (should (equal (get-text-property (- (cdr bounds) 1) 'face)
                             (list (cera--body-face)))))
            (cera-accept))
        (should (equal (cera-read nil "already written") "already writtenmore"))))))

(ert-deftest cera-completion-space-may-be-asked-for-when-it-is-needed ()
  "A frontend that draws above the field can ask for no room at all."
  (with-temp-buffer
    (insert "source\nnext")
    (goto-char 2)
    (cera-test--reading
        (lambda ()
          (let ((cera-completion-space (lambda () 4)))
            (should (= (cera--completion-space) 4))
            (cera--reserve-for-completion)
            (should-not (cera-test--reserved-lines)))
          (let ((completion-in-region-mode t))
            (let ((cera-completion-space (lambda () 4)))
              (cera--reserve-for-completion)
              (should (= (cera-test--reserved-lines) 4)))
            (let ((cera-completion-space (lambda () 0)))
              (cera--reserve-for-completion)
              (should-not (cera-test--reserved-lines))))
          (cera-accept))
      (should (equal (cera-read nil "note") "note")))))

(ert-deftest cera-a-pane-stacks-blocks-held-apart-by-their-gaps ()
  "A pane may be given blocks, each keeping the room it asks for beneath."
  (let* ((pane (cera-pane :id 'probe :kind 'readonly :bracket nil :prefix nil
                          :text (list (cons "" 8)
                                      (cons "first" 3)
                                      (cons "second" 0)
                                      (cons "" 8))))
         (rows (cera--pane-rows (cera--pane-blocks pane) 80))
         (spacing (mapcar (lambda (row)
                            (get-text-property 0 'line-spacing (cdr row)))
                          rows)))
    (should (equal (mapcar #'car rows) '("" "first" "second" "")))
    (should (equal spacing '(8 3 nil 8)))
    ;; A block with neither text nor gap is dropped, since the display gives
    ;; a line its full height or none at all.
    (should (equal (mapcar #'car (cera--pane-rows
                                  (list (cons "" 0) (cons "only" 0)) 80))
                   '("only")))))

(ert-deftest cera-a-pane-given-one-string-is-one-block-of-it ()
  (let ((pane (cera-pane :id 'probe :kind 'readonly :bracket nil :prefix nil
                         :text "one\ntwo")))
    (should (equal (cera--pane-blocks pane) '(("one\ntwo" . 0))))
    (should (equal (mapcar #'car (cera--pane-rows (cera--pane-blocks pane) 80))
                   '("one" "two")))
    (should (cera--pane-visible-p pane))
    (should-not (cera--pane-visible-p
                 (cera-pane :id 'probe :kind 'readonly :bracket nil :prefix nil
                            :text (list (cons "" 8) (cons "" 8)))))))

(ert-deftest cera-a-pane-may-cut-a-long-line-short-instead-of-carrying-it ()
  "A pane that does not wrap keeps a line of text to a line of itself."
  (let ((long (make-string 30 ?x)))
    (should (equal (mapcar #'car (cera--text-rows long 10 t))
                   '("xxxxxxxxxx" "xxxxxxxxxx" "xxxxxxxxxx")))
    (let ((cut (car (car (cera--text-rows long 10)))))
      (should (= (string-width cut) 10))
      (should (string-suffix-p "…" cut))
      (should (= (length (cera--text-rows long 10)) 1)))
    ;; The pane says which it wants, and wraps unless it says otherwise.
    (should (cera-pane-wrap (cera-pane :id 'probe :kind 'readonly :text "")))
    (should-not (cera-pane-wrap (cera-pane :id 'probe :kind 'readonly
                                           :text "" :wrap nil)))))

(ert-deftest cera-trailing-panes-open-a-row-under-an-empty-input ()
  "A pane after the input is drawn as the newline closing it.
The point at the end of the input stands on that newline, so the cursor
stays on the input's row, and the panes stay under whatever is typed."
  (with-temp-buffer
    (insert "source line\nnext line\n")
    (goto-char 3)
    (let ((cera-input-backend 'buffer)
          (cera-read-context-function
           (lambda (panes)
             (append panes (list (cera-pane :id 'status :kind 'readonly
                                            :text "status" :bracket nil))))))
      (cera-test--reading
          (lambda ()
            (cl-flet ((holder ()
                        (cl-find-if (lambda (overlay) (overlay-get overlay 'display))
                                    (overlays-in (point-min) (point-max)))))
              (let* ((shown (overlay-get (holder) 'display))
                     (newline (string-search "\n" shown)))
                (should (= (overlay-start (holder)) (cdr (cera--field-bounds))))
                (should (string-match-p "\\` +\n" shown))
                ;; An empty input still shows its box, which ends short of the
                ;; window's edge.
                (should (get-text-property 0 'face shown))
                (should (equal (get-text-property newline 'face shown)
                               (cera--pane-face)))
                ;; A string replacing text is drawn without its aligning spaces.
                (should-not (text-property-not-all newline (length shown) 'display nil
                                                   shown))
                (should (string-match-p "status" shown))
                ;; The panes stand on the buffer's ground, not the input's shade.
                (should (get-text-property (string-search "status" shown) 'face shown)))
              (let ((pad (string-search "\n" (overlay-get (holder) 'display))))
                (insert "typed")
                (cera--draw)
                ;; The box keeps its edge as the line grows into it.
                (should (= (string-search "\n" (overlay-get (holder) 'display))
                           (- pad (length "typed")))))
              (should (= (overlay-start (holder)) (cdr (cera--field-bounds))))
              (should (equal (cera-test--input) "typed")))
            (cera-accept))
        (cera-read nil "")))))

(ert-deftest cera-panes-align-to-the-input-s-own-prefix ()
  "A pane aligned to the input starts where the input's text does.
The input carries its prefix as a pane, whatever the option says when
the panes are drawn again."
  (with-temp-buffer
    (insert "source line\nnext line\n")
    (goto-char 3)
    (let ((cera-input-backend 'buffer)
          (cera-input-prefix nil))
      (cera-test--reading
          (lambda ()
            (cera-update-pane 'status "status")
            (let* ((shown (cl-some (lambda (overlay) (overlay-get overlay 'display))
                                   (overlays-in (point-min) (point-max))))
                   (lead (substring shown (1+ (string-search "\n" shown))
                                    (string-search "status" shown))))
              (should (equal lead (make-string (+ (cera--indent)
                                                  cera-bracket-width
                                                  cera-input-prefix-width
                                                  (string-width cera--bracket-onward))
                                               ?\s))))
            (cera-accept))
        (cera-read-stack-in-buffer
         (list (cera-pane :id 'source :kind 'readonly :bounds (cons 1 12))
               (cera-pane :id 'input :kind 'input :prefix "*")
               (cera-pane :id 'status :kind 'readonly :text "" :bracket nil
                          :align 'input))
         nil)))))

(ert-deftest cera-numbers-the-lines-below-as-the-buffer-had-them ()
  "The lines after an open field carry the numbers they had before it.
Its own lines push the native numbers along; they come back with it."
  (save-window-excursion
    (with-temp-buffer
      (insert "one\ntwo\nthree\nfour\n")
      (goto-char 2)
      (set-window-buffer (selected-window) (current-buffer))
      (setq-local display-line-numbers t)
      (let ((cera-input-backend 'buffer))
        (cera-test--reading
            (lambda ()
              (cera--number-below (selected-window))
              (let ((numbers (cera--session-numbers cera--active)))
                (should numbers)
                (dolist (overlay numbers)
                  (should (overlay-get overlay 'display-line-numbers-disable))
                  (should (> (overlay-start overlay) (cdr (cera--field-bounds)))))
                (let ((after (cl-find (save-excursion
                                        (goto-char (cdr (cera--field-bounds)))
                                        (forward-line 1)
                                        (point))
                                      numbers :key #'overlay-start)))
                  (should (string-match-p "\\` *2 \\'"
                                          (substring-no-properties
                                           (overlay-get after 'line-prefix))))))
              (cera-accept))
          (cera-read nil "note\nmore")))
      (should-not (cl-some (lambda (overlay) (overlay-get overlay 'display-line-numbers-disable))
                           (overlays-in (point-min) (point-max))))
      (should-not (memq #'cera--number-below pre-redisplay-functions)))))

(ert-deftest cera-a-pane-may-start-where-the-input-s-text-does ()
  "An unbracketed pane aligned to the input is held off past its bracket and prefix."
  (let ((cera-indent 0) (cera-input-prefix-width 2))
    (dolist (case '(("X" . 7) (nil . 2)))
      (let* ((cera-input-prefix (car case))
             (shown (cera--virtual-text
                     (cera-pane :id 'status :kind 'readonly :text "model"
                                :bracket nil :align 'input)
                     40))
             (lead (substring shown 0 (string-search "model" shown))))
        (should (equal (get-text-property 0 'display lead)
                       `(space :align-to ,(cdr case))))
        ;; Behind a prefix of the field's own, plain columns are left.
        (should (equal (substring-no-properties
                        (cera--virtual-text
                         (cera-pane :id 'status :kind 'readonly :text "model"
                                    :bracket nil :align 'input)
                         40 "> ")
                        0 (+ 2 (cdr case)))
                       (concat "> " (make-string (cdr case) ?\s))))))))

(ert-deftest cera-the-panes-hand-their-last-row-to-the-line-they-stand-on ()
  "Ending the panes in a newline of their own leaves a blank line behind."
  (with-temp-buffer
    (insert "alpha\nbeta")
    (goto-char (point-min))
    (let ((origin (line-end-position)))
      (should (eq (char-after origin) ?\n))
      ;; The room the last row asked for is what the buffer's newline takes on.
      (should (equal (cera--closing-newline
                      (concat "\npane" (propertize "\n" 'line-spacing 7))
                      origin)
                     7))
      (should (equal (cera--closing-newline "\npane\n" origin) 0))
      ;; Nothing to hand over where the panes do not end a line, or where the
      ;; line they stand on is not one either.
      (should-not (cera--closing-newline "\npane" origin))
      (should-not (cera--closing-newline "\npane\n" (point-min))))))

(ert-deftest cera-field-open-p-answers-for-the-buffer-the-field-is-read-for ()
  "A buffer rewriting itself asks this before erasing the field's lines."
  (with-temp-buffer
    (insert "alpha\n")
    (let ((buffer (current-buffer)))
      (should-not (cera-field-open-p))
      (cera-test--reading
          (lambda ()
            (should (cera-field-open-p))
            (should (cera-field-open-p buffer))
            (with-temp-buffer (should-not (cera-field-open-p)))
            (cera-accept))
        (cera-read nil "note"))
      (should-not (cera-field-open-p)))))

(provide 'cera-test)
(defvar cera-test-suppressed-mode-map
  (let ((map (make-sparse-keymap))
        (parent (make-sparse-keymap)))
    (suppress-keymap parent)
    (set-keymap-parent map parent)
    map)
  "A map that suppresses typing the way a compilation mode's does.")

(define-derived-mode cera-test-suppressed-mode fundamental-mode "Suppressed"
  "A mode suppressing typing without descending from `special-mode'.")

(ert-deftest cera-a-field-takes-letters-where-the-mode-map-suppresses-them ()
  "A buffer keeps typing to itself through a parent map alone."
  (with-temp-buffer
    (cera-test-suppressed-mode)
    (insert "a line of log\n")
    (goto-char (point-min))
    (should (eq (command-remapping #'self-insert-command) 'undefined))
    (cera-test--reading
        (lambda ()
          (should-not (command-remapping #'self-insert-command))
          (should (eq (key-binding "a") 'self-insert-command))
          (insert "written")
          (cera-accept))
      (should (equal (cera-read nil "") "written")))
    (should (eq (command-remapping #'self-insert-command) 'undefined))))

(defvar cera-test-forwarding-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [remap self-insert-command] #'cera-test--forward-key)
    map)
  "A map sending typed keys on the way a terminal's does.")

(defun cera-test--forward-key ()
  "Stand in for a terminal command taking a typed key."
  (interactive)
  (error "The key went to the terminal"))

(define-derived-mode cera-test-forwarding-mode fundamental-mode "Forwarding"
  "A mode sending typing on rather than inserting it.")

(ert-deftest cera-a-field-takes-letters-where-the-mode-map-sends-them-on ()
  "A buffer remapping typing to a command of its own lends it to the field."
  (with-temp-buffer
    (cera-test-forwarding-mode)
    (insert "$ make\n")
    (goto-char (point-min))
    (cera-test--reading
        (lambda ()
          (should-not (command-remapping #'self-insert-command))
          (should (eq (key-binding "a") 'self-insert-command))
          (insert "written")
          (cera-accept))
      (should (equal (cera-read nil "") "written")))
    (should (eq (command-remapping #'self-insert-command)
                'cera-test--forward-key))))

(defun cera-test--virtual-overlay ()
  "Return the overlay carrying the active session's virtual panes."
  (seq-find (lambda (overlay) (overlay-get overlay 'before-string))
            (overlays-in (point-min) (point-max))))

(defun cera-test--panes-over (line)
  "Open a field on LINE under a bracketless pane and return what is drawn.
The answer is the anchored line's `line-prefix' and the tail of the text
the panes are drawn as."
  (with-temp-buffer
    (insert "alpha\nbeta\n")
    (goto-char (point-min))
    (forward-line (1- line))
    (let (drawn
          (cera-read-context-function
           (lambda (panes)
             (cons (cera-pane :id 'above :kind 'readonly :text "a note"
                              :bracket nil :prefix nil)
                   panes))))
      (cera-test--reading
          (lambda ()
            (let ((overlay (cera-test--virtual-overlay))
                  (prefix (get-char-property (line-beginning-position 0) 'line-prefix)))
              (setq drawn
                    (list (and (stringp prefix) (substring-no-properties prefix))
                          (substring-no-properties
                           (overlay-get overlay 'before-string)))))
            (cera-accept))
        (cera-read nil "" (cons (line-beginning-position) (line-end-position)) nil))
      drawn)))

(ert-deftest cera-panes-over-the-first-line-carry-its-bracket-themselves ()
  "A line with none above it keeps its bracket in front of its own text."
  (pcase-let ((`(,prefix ,drawn) (cera-test--panes-over 1)))
    (should (equal prefix ""))
    (should (string-suffix-p "╭ " drawn))
    (should (string-match-p "a note" drawn)))
  (pcase-let ((`(,prefix ,drawn) (cera-test--panes-over 2)))
    (should (equal prefix "╭ "))
    (should-not (string-suffix-p "╭ " drawn))
    (should (string-prefix-p "\n" drawn))))


;;;; Panes shown outside a field

(defun cera-test--shown-text (shown)
  "Return the text SHOWN draws, without its properties."
  (substring-no-properties
   (overlay-get (car (cera-shown-overlays shown)) 'before-string)))

(ert-deftest cera-pane-show-draws-panes-under-the-line-without-a-field ()
  "Shown panes hang off the line they were shown on, with no field open."
  (with-temp-buffer
    (insert "alpha\nbeta\n")
    (let ((shown (cera-pane-show
                  (list (cera-pane :id 'note :kind 'readonly :text "a note"))
                  2)))
      (should-not cera--active)
      (should (equal (list shown) cera--shown))
      (let ((overlay (car (cera-shown-overlays shown))))
        (should (= (overlay-start overlay) 7))
        (should (string-prefix-p "╭ a note" (cera-test--shown-text shown))))
      (goto-char 1)
      (insert "new\n")
      (should (= (overlay-start (car (cera-shown-overlays shown))) 11)))))

(ert-deftest cera-pane-update-replaces-what-is-shown ()
  (with-temp-buffer
    (insert "alpha\n")
    (let ((shown (cera-pane-show
                  (list (cera-pane :id 'note :kind 'readonly :text "before"))
                  1)))
      (cera-pane-update shown (list (cera-pane :id 'note :kind 'readonly
                                               :text "after")))
      (should (= 1 (length (cera-shown-overlays shown))))
      (should (string-match-p "after" (cera-test--shown-text shown)))
      (should-not (string-match-p "before" (cera-test--shown-text shown))))))

(ert-deftest cera-pane-remove-takes-the-panes-and-the-hooks-away ()
  (with-temp-buffer
    (insert "alpha\n")
    (let ((shown (cera-pane-show
                  (list (cera-pane :id 'note :kind 'readonly :text "a note"))
                  1)))
      (should (memq #'cera--reflow-shown window-size-change-functions))
      (cera-pane-remove shown)
      (should-not cera--shown)
      (should-not (cera-shown-overlays shown))
      (should-not (seq-some (lambda (o) (overlay-get o 'before-string))
                            (overlays-in (point-min) (point-max))))
      (should-not (memq #'cera--reflow-shown window-size-change-functions)))))

(ert-deftest cera-pane-show-at-the-end-of-a-buffer-without-a-newline ()
  (with-temp-buffer
    (insert "alpha")
    (let ((shown (cera-pane-show
                  (list (cera-pane :id 'note :kind 'readonly :text "a note"))
                  3)))
      (let ((overlay (car (cera-shown-overlays shown))))
        (should (= (overlay-start overlay) (point-max)))
        (should (string-prefix-p "\n" (overlay-get overlay 'after-string)))))))

(ert-deftest cera-shown-panes-outlive-a-field-read-over-them ()
  "Opening and closing a field leaves the panes shown outside it alone."
  (with-temp-buffer
    (insert "alpha\nbeta\n")
    (let ((shown (cera-pane-show
                  (list (cera-pane :id 'note :kind 'readonly :text "a note"))
                  1)))
      (goto-char 1)
      (cera-test--reading
          (lambda () (insert "written") (cera-accept))
        (should (equal (cera-read nil "") "written")))
      (should (overlay-buffer (car (cera-shown-overlays shown))))
      (should (string-match-p "a note" (cera-test--shown-text shown))))))

(ert-deftest cera-shown-panes-reflow-when-a-window-changes-width ()
  (with-temp-buffer
    (insert "alpha\n")
    (let* ((widths '((nil . 80)))
           (shown (cl-letf (((symbol-function 'cera--display-widths)
                             (lambda () widths)))
                    (cera-pane-show
                     (list (cera-pane :id 'note :kind 'readonly
                                      :text "one two three four five six"))
                     1)))
           (wide (cera-test--shown-text shown)))
      (setq widths '((nil . 12)))
      (cl-letf (((symbol-function 'cera--display-widths) (lambda () widths)))
        (cera--reflow-shown))
      (should (> (cl-count ?\n (cera-test--shown-text shown))
                 (cl-count ?\n wide))))))

(ert-deftest cera-pane-indent-sets-in-every-row-it-wraps-to ()
  "An indented pane keeps its indentation on the rows wrapping carries on."
  (let* ((pane (cera-pane :id 'reply :kind 'readonly :bracket nil :indent 4
                          :text "one two three four five six seven"))
         (rows (split-string (substring-no-properties
                              (cera--virtual-text pane 16))
                             "\n" t)))
    (should (> (length rows) 1))
    (dolist (row rows)
      (should (string-prefix-p "    " row))
      (should (<= (string-width row) 16)))))

(ert-deftest cera-pane-wraps-at-the-last-space-that-fits ()
  "Wrapping breaks between words, and a word too wide for a row where it ends."
  (should (equal (mapcar #'car (cera--text-rows "one two three four" 9 t))
                 '("one two" "three" "four")))
  (should (equal (mapcar #'car (cera--text-rows "abcdefghij" 4 t))
                 '("abcd" "efgh" "ij"))))

(ert-deftest cera-pane-right-measures-the-faced-row-in-pixels ()
  "A larger face needs more room even with the same number of letters."
  (skip-unless (display-graphic-p))
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "x\n")
      (let* ((shown (cera-pane-show
                     (list (cera-pane :kind 'readonly :text "wide" :face '(:height 2.0))
                           (cera-pane :kind 'readonly :text "wide" :face 'default))
                     1 'right))
             (rows (split-string (overlay-get (car (cera-shown-overlays shown))
                                              'before-string)
                                 "\n" t)))
        (pcase-let ((`(space :align-to (- right (,large)))
                     (get-text-property 0 'display (car rows)))
                    (`(space :align-to (- right (,small)))
                     (get-text-property 0 'display (cadr rows))))
          (should (> large small)))))))

(ert-deftest cera-pane-right-aligns-each-row-and-keeps-the-inset ()
  "Each wrapped row and reply ends two columns before the right edge."
  (with-temp-buffer
    (insert "code\n")
    (let ((cera-pane-right-padding 2))
      (cl-letf (((symbol-function 'cera--display-widths) (lambda () '((nil . 16)))))
        (let* ((shown (cera-pane-show
                       (list (cera-pane :kind 'readonly :text "one two" :max-width 4)
                             (cera-pane :kind 'readonly :text "ok" :indent 2))
                       1 'right))
               (overlay (car (cera-shown-overlays shown))))
          (should (equal (overlay-get overlay 'before-string)
                         "       one\n           two\n            ok"))
          (should (equal (buffer-string) "code\n"))
          (should-not (get-text-property 1 'face)))))))

(ert-deftest cera-pane-right-moves-below-and-reflows-after-update ()
  "A note that would cover the source gets its own row."
  (with-temp-buffer
    (insert "abcdefgh")
    (let ((cera-pane-right-padding 1))
      (cl-letf (((symbol-function 'cera--display-widths) (lambda () '((nil . 12)))))
        (let ((shown (cera-pane-show (list (cera-pane :kind 'readonly :text "xyz"))
                                     1 'right)))
          (should (equal (overlay-get (car (cera-shown-overlays shown)) 'after-string)
                         "\n        xyz"))
          (cera-pane-update shown (list (cera-pane :kind 'readonly :text "ok")))
          (should (equal (overlay-get (car (cera-shown-overlays shown)) 'after-string)
                         " ok")))))))

(ert-deftest cera-pane-show-beside-sets-rows-out-from-the-column ()
  "Beside a line the first row starts at COLUMN and the rest under it."
  (with-temp-buffer
    (insert "alpha\nbeta\n")
    (cl-letf (((symbol-function 'cera--display-widths) (lambda () '((nil . 30)))))
      (let* ((shown (cera-pane-show
                     (list (cera-pane :id 'note :kind 'readonly
                                      :text "one two three four five six")
                           (cera-pane :id 'reply :kind 'readonly :indent 2
                                      :text "seven"))
                     2 10))
             (overlay (car (cera-shown-overlays shown)))
             (rows (split-string (substring-no-properties
                                  (overlay-get overlay 'before-string))
                                 "\n")))
        (should (= (overlay-start overlay) 6))
        (should (equal rows '("     one two three four" "          five six"
                              "            seven")))
        (goto-char 6)
        (insert "!")
        (should (= (overlay-start overlay) 7))))))

(ert-deftest cera-pane-show-beside-a-line-past-the-edge-opens-a-line-below ()
  "A first row with no room left past its line starts under it, at COLUMN."
  (should (equal (split-string (substring-no-properties
                                (cera--beside-text
                                 (list (cera-pane :id 'note :kind 'readonly
                                                  :text "one two"))
                                 30 10 40))
                               "\n")
                 '("" "          one two"))))

(ert-deftest cera-pane-show-beside-a-wrapped-line-follows-its-last-row ()
  "A wrapped line is measured from the start of the row it ends on."
  (save-window-excursion
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (setq truncate-lines nil)
      (insert (make-string (+ (window-body-width) 5) ?x))
      (should (< (cera--last-row-column (selected-window)) 10))
      (setq truncate-lines t)
      (should (> (cera--last-row-column (selected-window))
                 (window-body-width))))))

(ert-deftest cera-display-widths-leave-out-line-numbers ()
  "Columns taken by line numbers are columns a pane row cannot use."
  (save-window-excursion
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (cl-letf (((symbol-function 'line-number-display-width)
                 (lambda (&optional _) 4)))
        (should (equal (cera--display-widths)
                       (list (cons (selected-window)
                                   (- (window-body-width) 4)))))))))

(ert-deftest cera-pane-show-beside-the-last-line-without-a-newline ()
  (with-temp-buffer
    (insert "alpha")
    (let* ((shown (cera-pane-show
                   (list (cera-pane :id 'note :kind 'readonly :text "a note"))
                   1 10))
           (overlay (car (cera-shown-overlays shown))))
      (should (= (overlay-start overlay) (point-max)))
      (should (string-match-p "a note" (overlay-get overlay 'after-string))))))

(ert-deftest cera-pane-max-width-caps-rows-however-wide-the-window ()
  "A row, its indentation included, stays within MAX-WIDTH."
  (let* ((pane (cera-pane :id 'note :kind 'readonly :bracket nil :indent 2
                          :max-width 20
                          :text "one two three four five six seven eight nine"))
         (rows (split-string (substring-no-properties
                              (cera--virtual-text pane 200))
                             "\n" t)))
    (should (> (length rows) 1))
    (dolist (row rows)
      (should (<= (string-width row) 20))))
  (should (equal (split-string (substring-no-properties
                                (cera--beside-text
                                 (list (cera-pane :id 'note :kind 'readonly
                                                  :max-width 10
                                                  :text "one two three"))
                                 200 4 2))
                               "\n")
                 '("  one two" "    three"))))

(ert-deftest cera-shown-panes-do-not-take-the-face-of-their-line ()
  "Panes shown under or beside a line are drawn in their own faces.
The line they hang from keeps its face up to where it ends."
  (dolist (column '(nil 10))
    (with-temp-buffer
      (insert (propertize "+added\n" 'face 'diff-added) "next\n")
      (let* ((shown (cera-pane-show
                     (list (cera-pane :id 'note :kind 'readonly :bracket nil
                                      :indent 2 :text "a note"))
                     1 column))
             (overlay (car (cera-shown-overlays shown)))
             (text (overlay-get overlay 'before-string))
             (at (string-search "a note" text)))
        (should (equal (get-text-property at 'face text) (cera--pane-face)))
        (should (equal (get-text-property (1- at) 'face text) (cera--pane-face)))
        (when column
          (should (equal (overlay-get overlay 'face) (cera--pane-face))))))))

(ert-deftest cera-shown-panes-below-a-line-open-the-next-one ()
  "Moving down from a line with panes under it lands on the next line.
The rows open the next line, so they stand for its start rather than
for the end of the line above, where a cursor would stay put."
  (with-temp-buffer
    (insert "alpha\nbeta\ngamma\n")
    (cera-pane-show (list (cera-pane :id 'note :kind 'readonly :bracket nil
                                     :text "one\ntwo"))
                    1)
    (let ((overlay (car (seq-filter (lambda (o) (overlay-get o 'cera))
                                    (overlays-in (point-min) (point-max))))))
      (should (= (overlay-start overlay) 7))
      (should (= (overlay-end overlay) 7)))))
