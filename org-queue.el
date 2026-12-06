;;; org-queue.el --- Org task queues: agenda, format, pairwise ranking  -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; The Emacs side of task queues kept in Org files and changed by agents
;; through org-workspace (https://github.com/datacore-one/org-workspace),
;; such as springdel's ADR-0115 queue, run by tasks.py; and of any project
;; that keeps its tasks in Org files.
;;
;; - `org-queue-agenda': the agenda over the *.org files of the current
;;   project (project.el), not over a fixed directory.
;; - The TODO keywords of org-workspace and datacore-messaging; the
;;   priorities A > B > C, a task without a cookie counting as B.
;; - org-workspace's on-disk format (`:KEY: value', tags one space after the
;;   title), so that Emacs and the agents do not reformat each other's lines.
;; - Agenda lists in the queue's order, tasks.py's `rank()': the priority,
;;   then the higher SCORE, then the older CREATED, then the ID; a task's
;;   steps right under it. `Q' in the agenda's menu shows the queue so, the
;;   steps indented with dots by depth.
;; - `org-queue-rank': the tasks of one priority ranked pairwise. Two tasks
;;   open side by side, full text; you say which matters more; the answers
;;   become each task's :SCORE: (Elo), written once when the session ends.
;;   Ranked are the tasks tasks.py ranks: open top-level headings, not the
;;   steps under them, not the notes of inbox.org, none in REVIEW, none
;;   claimed (CLAIMED_BY).
;;
;; Use:
;;
;;   (load-file "/path/to/org-queue.el")
;;   (global-set-key (kbd "C-c o a") #'org-queue-agenda)
;;   (global-set-key (kbd "C-c o p") #'org-queue-rank)
;;
;; Loading it sets Org's options globally: `org-todo-keywords', the
;; `org-priority-*' options, `org-property-format', `org-tags-column',
;; `org-agenda-sorting-strategy' and `org-agenda-cmp-user-defined'. It
;; advises `org-priority' and adds to `kill-emacs-hook'. It binds no keys.
;;
;; Emacs 29.1 or later (`defvar-keymap', Org's `org-fold'); written on
;; Emacs 30.2 with its Org 9.7.

;;; Code:

(require 'org)
(require 'org-agenda)
(require 'subr-x)  ; `string-blank-p' on Emacs 29

;;;; The agenda of the current project

;; The agenda is built from the *.org files of the active project (project.el,
;; the same project `C-x p' works with), not from a fixed directory.
;; `project-files' goes through `git ls-files' for VC projects, so
;; .gitignore'd trees (_opam, node_modules, .venv, ...) are skipped and the
;; scan stays fast. Outside any project it asks for one, like `C-x p f'.
;; `org-agenda-files' is set globally rather than let-bound, so that `g'/`r'
;; in the agenda buffer rebuild from the same project.
(require 'project)  ; `project-files' is not autoloaded, only `project-current'
(defun org-queue-project-files ()
  "Return the *.org files of the current project."
  (seq-filter (lambda (f) (string-suffix-p ".org" f))
              (project-files (project-current t))))

(defun org-queue-agenda ()
  "Run `org-agenda' over the *.org files of the current project."
  (interactive)
  (let ((files (org-queue-project-files)))
    (unless files
      (user-error "No .org files in project %s"
                  (project-root (project-current t))))
    (setq org-agenda-files files)
    (call-interactively #'org-agenda)))

;; TODO keywords: union of the two Datacore vocabularies, merged into one
;; sequence whose order agrees with both, so C-c C-t / S-left / S-right walk
;; every state without switching sets:
;;   org-workspace (DIP-0009 v2.0, `StateConfig.default'):
;;     #+SEQ_TODO: TODO NEXT WAITING REVIEW | DONE DEFERRED CANCELLED
;;     https://github.com/datacore-one/org-workspace
;;   datacore-messaging (lib/message_store.py, lib/agent_inbox.py):
;;     #+TODO: TODO WAITING QUEUED WORKING | DONE CANCELLED ARCHIVED
;;     https://github.com/datafund/datacore-messaging
;; DEFERRED and ARCHIVED sit right of `|' (done class) exactly as in both
;; sources, so they drop out of the agenda's TODO list.
;; Caveat: in Emacs a file's own #+TODO:/#+SEQ_TODO: header REPLACES this list
;; for that file, while org-workspace's parser ADDS the header to its canonical
;; set (see its OVERVIEW.md). A messaging inbox.org therefore won't recognise
;; NEXT/REVIEW/DEFERRED in Emacs, though org-workspace would.
(setq org-todo-keywords
      '((sequence "TODO" "NEXT" "WAITING" "QUEUED" "WORKING" "REVIEW"
                  "|" "DONE" "DEFERRED" "CANCELLED" "ARCHIVED")))

;; Priority classes: [#A] > [#B] > [#C]; a task without a cookie counts as
;; [#B] -- Org's default, and the rule of springdel's tasks.py ("none reads as
;; B"), whose `check' allows A, B and C only. An earlier draft had a lowest
;; class D for "no cookie", as org-workspace's `next_action()' ranks it last;
;; not wanted. These are Org's defaults, set here because the code below
;; relies on them.
(setq org-priority-highest ?A
      org-priority-lowest ?C
      org-priority-default ?B)

;; One on-disk format with org-workspace, so that diffs do not flip between
;; two writers. org-workspace rewrites every line of a property drawer it
;; touches as `:KEY: value' (one space; springdel's task queue holds only
;; that form) and every heading it touches with its tags one space after the
;; title. Emacs by default pads values to a column (`:SCORE:    1630') and
;; right-aligns tags. Orgzly, too, puts tags right after the title.
(setq org-property-format "%s %s"
      org-tags-column 0)

;; Task order in agenda lists: the order of springdel's tasks.py `rank()' --
;; class (no cookie = B), then the higher :SCORE: (pairwise rank inside the
;; class, see `org-queue-rank' below; none = 1500), then the older :CREATED:,
;; then :ID: -- so that the agenda and `tasks.py ls' list a queue alike. The
;; state is no key, as in tasks.py: which task to take is a filter there
;; (`tasks.py next' = the first NEXT no one claimed, its analogue of
;; org-workspace's `next_action()'), and here too (`C-c o a T', NEXT). An
;; earlier version put NEXT before the other states, which left WAITING and
;; REVIEW mixed in with TODO. In the day/week view times, deadlines and
;; scheduled dates still come first (urgency-down), and this order only
;; breaks the remaining ties.
;; A step -- an open heading under an open top-level task -- has no place
;; of its own in the queue: it takes its task's, and among its task's lines
;; the outline's order. So a task's steps stand right under it, in the
;; order of its file, wherever the task ranks. Under a top-level heading
;; that is no task (a project's title in an ordinary Org file) every
;; heading keeps its own rank, as before.
(require 'cl-lib)
(defconst org-queue-score-default 1500
  "SCORE of a task not compared yet: the average of its class.")

(defun org-queue-entry-class ()
  "Priority class of the heading at point: its cookie, else the default (B)."
  (or (nth 3 (org-heading-components)) org-priority-default))

(defun org-queue-entry-number (property default)
  "PROPERTY of the entry at point as a number, or DEFAULT if unset/non-numeric."
  (let ((v (org-entry-get nil property)))
    (if (and v (string-match-p "\\`[ \t]*-?[0-9]+\\(?:\\.[0-9]+\\)?[ \t]*\\'" v))
        (string-to-number v)
      default)))

(defun org-queue--rank-key ()
  "(CLASS SCORE CREATED ID) of the heading at point."
  (list (org-queue-entry-class)
        (org-queue-entry-number "SCORE" org-queue-score-default)
        (or (org-entry-get nil "CREATED") "")
        (or (org-entry-get nil "ID") "")))

(defun org-queue-agenda-sort-key (item)
  "Rank of agenda ITEM as (CLASS SCORE CREATED ID ROOT POS), or nil if it
is no heading. For a step under an open top-level task the first four are
the task's; ROOT is (BUFFER . POSITION) of the heading they come from,
POS the item's own place."
  (let ((m (or (get-text-property 0 'org-hd-marker item)
               (get-text-property 0 'org-marker item))))
    (when (and m (marker-buffer m))
      (org-with-point-at m
        (when (ignore-errors (org-back-to-heading t) t)
          (let* ((pos (point))
                 (top (save-excursion (while (org-up-heading-safe)) (point)))
                 (root (if (and (/= top pos)
                                (save-excursion (goto-char top) (org-entry-is-todo-p)))
                           top
                         pos)))
            (append (save-excursion (goto-char root) (org-queue--rank-key))
                    (list (cons (current-buffer) root) pos))))))))

(defun org-queue-agenda-cmp (a b)
  "1 if agenda item A comes before B, -1 if after, nil if equal.
The order of tasks.py's `rank()': class, higher SCORE, older CREATED, ID;
the lines of one task (it and its steps) in the order of its file."
  (let ((ka (org-queue-agenda-sort-key a))
        (kb (org-queue-agenda-sort-key b)))
    (when (and ka kb)
      (cl-destructuring-bind (ca sa ta ia ra pa) ka
        (cl-destructuring-bind (cb sb tb ib rb pb) kb
          (cond ((/= ca cb) (if (< ca cb) 1 -1)) ; ?A < ?B: A first
                ((/= sa sb) (if (> sa sb) 1 -1))
                ((not (string= ta tb)) (if (string< ta tb) 1 -1))
                ((not (string= ia ib)) (if (string< ia ib) 1 -1))
                ((and (equal ra rb) (/= pa pb)) (if (< pa pb) 1 -1))))))))

(setq org-agenda-cmp-user-defined #'org-queue-agenda-cmp)
(setq org-agenda-sorting-strategy
      '((agenda habit-down time-up urgency-down user-defined-down category-keep)
        (todo user-defined-down category-keep)
        (tags user-defined-down category-keep)
        (search category-keep)))

;; `Q' in the agenda's menu (`C-c o a Q'): the queue as `tasks.py ls' lists
;; it, the open tasks in its order, with each task's open steps right under
;; it, indented with dots by depth. Org indents sublevels only in tag and
;; property searches, hence a search for every open entry ("/!") rather
;; than the TODO list. The notes of inbox.org are left out, as tasks.py
;; leaves them. (`q' in that menu quits it.)
(add-to-list 'org-agenda-custom-commands
             '("Q" "Queue: tasks in order, their steps under them"
               tags-todo "/!"
               ((org-tags-match-list-sublevels 'indented)
                (org-agenda-overriding-header
                 "Queue: tasks in order, their steps under them")
                (org-agenda-files
                 (cl-remove-if (lambda (f) (member (file-name-nondirectory f)
                                                   org-queue-rank-skip-files))
                               (org-agenda-files))))))

;; Pairwise ranking inside one priority class: Bradley-Terry, updated online
;; (that is Elo). `C-c o p' asks for a class, then opens two of its open
;; tasks side by side, each in its own window with its full text (see
;; `org-queue-rank--preview'). In either window: 1 / 2 = which one matters more
;; (left / right), = equal, s skip, q stop and save, ? repeat the help line.
;; The answers are kept in memory, as each task's gain in SCORE and
;; SCORE_N, and written once, when the session ends (q, a new `C-c o p'
;; over a session left open, leaving Emacs): one save per file. So a
;; springdel task queue gets one `edit outside the tool' commit per session
;; (tasks.py commits what was saved outside it, at its watcher's next look),
;; not one per look; and its files stay unmodified meanwhile, so the agents'
;; saves keep coming in. If Emacs dies before the end, the session's answers
;; are lost. No comparison log and no :ID: are needed: the score lives in
;; the task. Simulated against a full Bradley-Terry fit on the
;; same answers, the online update ranks within 0.02 rank correlation of it.
;;   :SCORE:    Elo points, 1500 = class average; +200 = beats an average
;;              task of its class ~76% of the time.
;;   :SCORE_N:  answers so far. The least compared task is asked first,
;;              against the task with the closest score. Its step shrinks
;;              with N but has a floor, so an old score can still move.
;; Changing a task's class in Emacs (C-c ,  S-up/down  `,' in the agenda)
;; drops its SCORE/SCORE_N: a score only ranks a task within its own class.
;; A cookie changed outside Emacs (Orgzly, agents) keeps the old score until
;; a few comparisons correct it.
;; Files may change on disk during a session (an agent saves through
;; org-workspace; `global-auto-revert-mode' then re-reads the buffer). A
;; revert only keeps markers in the unchanged head and tail of the file, so
;; a marker is never trusted for the write: every new pair re-reads the
;; changed files (`org-queue-rank--sync') and collects the class afresh, and
;; the final write re-reads them again, finds each task by its title, open
;; and of its class (`org-queue-rank--find'), and adds the session's gain to
;; the SCORE/SCORE_N the file holds then. A gain, not a value: a SCORE
;; changed meanwhile is kept, and Elo's updates add up. A task closed,
;; renamed or re-classed meanwhile is left alone, and the end says so.
(cl-defstruct (org-queue-task (:constructor org-queue-task-create))
  marker key class title file score n)

;; A task's gain over a session; its key is the task's (FILE . TITLE).
(cl-defstruct (org-queue-gain (:constructor org-queue-gain-create))
  class (score 0.0) (n 0))

(defun org-queue-rank--sync (buf)
  "Re-read BUF from disk if its file changed there (say, an agent saved it).
A buffer with unsaved edits is left alone; Emacs asks as usual on saving."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (unless (or (buffer-modified-p) (verify-visited-file-modtime buf))
        (revert-buffer t t t)))))

;; What is ranked: the tasks tasks.py ranks, its `roots()' -- the top-level
;; headings, open, of the task files. Not the steps under a task (they have
;; states of their own, but no place in the queue), not the developer's notes
;; in inbox.org (no tasks yet), and not a task whose place decides nothing
;; now: one in REVIEW (its work is done and awaits acceptance; reworked, it
;; returns to NEXT with its score), or one claimed (CLAIMED_BY: a session
;; works on it; its place matters again once it is let go). DEFERRED needs no
;; rule: the queue's vocabulary puts it among the done states, which
;; `org-entry-is-todo-p' leaves out. WAITING and TODO are ranked: they
;; return to, or become, NEXT. These rules choose what is compared; the
;; final write still records the answers of a task claimed or put in REVIEW
;; during the session.
(defvar org-queue-rank-skip-files '("inbox.org")
  "Org files of a project whose headings are never ranked (tasks.py's INBOX).")

(defvar org-queue-rank-skip-states '("REVIEW")
  "Open states whose tasks are never ranked.")

(defun org-queue-rank--top-task-p ()
  "Whether the heading at point is a top-level open task."
  (and (= (org-current-level) 1) (org-entry-is-todo-p)))

(defun org-queue-rank--task-p ()
  "Whether the heading at point is a task to rank now: a top-level open
task, in no state of `org-queue-rank-skip-states', and claimed by no one
(an empty CLAIMED_BY, as org-workspace's release leaves it, is no claim)."
  (and (org-queue-rank--top-task-p)
       (not (member (org-get-todo-state) org-queue-rank-skip-states))
       (string-blank-p (or (org-entry-get nil "CLAIMED_BY") ""))))

(defun org-queue-rank--find (title class)
  "Position of the one top-level open task of the current buffer with
TITLE and CLASS; nil when there is none, or more than one."
  (let (hits)
    (org-with-wide-buffer
     (org-map-entries
      (lambda ()
        (when (and (org-queue-rank--top-task-p)
                   (equal (org-get-heading t t t t) title)
                   (= (org-queue-entry-class) class))
          (push (point) hits)))
      nil 'file))
    (and (= (length hits) 1) (car hits))))

(defvar org-queue-rank-enough 6
  "SCORE_N every task of a class reaches before the help says: fine to stop.
Each answer counts for both tasks of its pair, so 6 is some 3 answers per
task. Simulated, 3 answers per task leave no gross mistakes (an A taken
for a C) and further answers gain little; 6 comparisons also put a task
new to a ranked class of 20 within a place or so of its own.")

(defconst org-queue-score-scale (/ 400 (log 10))
  "Elo points per natural-log unit of Bradley-Terry strength.")

(defun org-queue-score-step (n)
  "Elo K for a task compared N times: ~260 points when new, never below ~60."
  (* org-queue-score-scale (max 0.35 (/ 1.5 (+ 1 (* 0.5 n))))))

(defun org-queue--min-by (fn list)
  "Element of LIST with the smallest (FN element), ties broken at random."
  (let (best best-key)
    (dolist (x list best)
      (let ((k (+ (funcall fn x) (/ (random 1000) 1e6))))
        (when (or (null best-key) (< k best-key))
          (setq best x best-key k))))))

(defun org-queue-rank--tasks ()
  "The tasks to rank of the current project as `org-queue-task' records.
See `org-queue-rank--task-p' and `org-queue-rank-skip-files'."
  (let (tasks)
    (dolist (file (cl-remove-if (lambda (f) (member (file-name-nondirectory f)
                                                    org-queue-rank-skip-files))
                                (org-queue-project-files)))
      (with-current-buffer (find-file-noselect file t) ; no "changed on disk" query
        (org-queue-rank--sync (current-buffer))
        (org-with-wide-buffer
         (org-map-entries
          (lambda ()
            (when (org-queue-rank--task-p)
              (push (org-queue-task-create
                     :marker (point-marker)
                     :key (cons (buffer-file-name) (org-get-heading t t t t))
                     :class (org-queue-entry-class)
                     :title (org-get-heading t t t t)
                     :file (file-name-nondirectory file)
                     :score (org-queue-entry-number "SCORE" org-queue-score-default)
                     :n (org-queue-entry-number "SCORE_N" 0))
                    tasks)))
          nil 'file))))
    (nreverse tasks)))

(defun org-queue-rank--pair (pool seen)
  "Least compared task of POOL and its closest-scored partner.
Pairs already in SEEN (this session, as task keys) are avoided while
possible. The partner is one compared before, when there is one: two
tasks never compared both stand at 1500, the closest pair there is, and
an answer between them would say nothing of their place among the rest.
So a task new to a ranked class starts against the rated task nearest
the class's middle, and walks to its place much as in a binary search."
  (let* ((a (org-queue--min-by #'org-queue-task-n pool))
         (others (remq a pool))
         (fresh (or (cl-remove-if
                     (lambda (b)
                       (let ((ka (org-queue-task-key a)) (kb (org-queue-task-key b)))
                         (or (member (cons ka kb) seen) (member (cons kb ka) seen))))
                     others)
                    others))
         (rated (cl-remove-if (lambda (b) (zerop (org-queue-task-n b))) fresh))
         (b (org-queue--min-by (lambda (b) (abs (- (org-queue-task-score b)
                                                (org-queue-task-score a))))
                            (or rated fresh))))
    (if (zerop (random 2)) (cons a b) (cons b a)))) ; no left/right bias

(defun org-queue-rank--answer (s a b result)
  "Record in session S RESULT for A against B: 1.0 A wins, 0.0 B wins,
0.5 equal. Memory only: A's and B's gains grow, written at the end."
  (let* ((ra (org-queue-task-score a))
         (rb (org-queue-task-score b))
         (ea (/ 1.0 (+ 1 (expt 10.0 (/ (- rb ra) 400.0)))))
         (da (* (org-queue-score-step (org-queue-task-n a)) (- result ea)))
         (db (* (org-queue-score-step (org-queue-task-n b)) (- ea result))))
    (dolist (change (list (cons a da) (cons b db)))
      (let* ((task (car change))
             (gains (org-queue-rank-session-gains s))
             (gain (or (gethash (org-queue-task-key task) gains)
                       (puthash (org-queue-task-key task)
                                (org-queue-gain-create :class (org-queue-task-class task))
                                gains))))
        (cl-incf (org-queue-gain-score gain) (cdr change))
        (cl-incf (org-queue-gain-n gain))
        (cl-incf (org-queue-task-score task) (cdr change))
        (cl-incf (org-queue-task-n task))))))

(defun org-queue-rank--with-gain (s task)
  "TASK as read from its file, plus its gain so far in session S."
  (let ((gain (gethash (org-queue-task-key task) (org-queue-rank-session-gains s))))
    (when gain
      (cl-incf (org-queue-task-score task) (org-queue-gain-score gain))
      (cl-incf (org-queue-task-n task) (org-queue-gain-n gain)))
    task))

(defun org-queue-rank--flush (s)
  "Write the gains of session S, one save per file; return (WRITTEN . LOST).
Each file is re-read if it changed on disk, each task found by its title,
open and of its class, and its gain added to the SCORE/SCORE_N the file
holds now. LOST counts the tasks no longer found for sure."
  (let ((by-file (make-hash-table :test #'equal))
        (written 0)
        (lost 0))
    (maphash (lambda (key gain) (push (cons (cdr key) gain) (gethash (car key) by-file)))
             (org-queue-rank-session-gains s))
    (maphash
     (lambda (file entries)
       (if (not (file-exists-p file))
           (cl-incf lost (length entries))
         (with-current-buffer (find-file-noselect file t)
           (org-queue-rank--sync (current-buffer))
           (dolist (entry entries)
             (let* ((gain (cdr entry))
                    (at (org-queue-rank--find (car entry) (org-queue-gain-class gain))))
               (if (not at)
                   (cl-incf lost)
                 (org-with-wide-buffer
                  (goto-char at)
                  (org-entry-put nil "SCORE" (number-to-string
                                              (round (+ (org-queue-entry-number "SCORE" org-queue-score-default)
                                                        (org-queue-gain-score gain)))))
                  (org-entry-put nil "SCORE_N" (number-to-string
                                                (+ (org-queue-entry-number "SCORE_N" 0)
                                                   (org-queue-gain-n gain)))))
                 (cl-incf written))))
           (when (buffer-modified-p)
             (let ((save-silently t)) (save-buffer))))))
     by-file)
    (clrhash (org-queue-rank-session-gains s))
    (cons written lost)))

(defun org-queue-rank--read-class (tasks)
  "Ask which priority class of TASKS to rank; return its character."
  (let* ((classes (sort (delete-dups (mapcar #'org-queue-task-class tasks)) #'<))
         (label (lambda (c)
                  (format "%c%s(%d)" c
                          (if (= c org-priority-default) "+none" "") ; B with no cookie
                          (cl-count c tasks :key #'org-queue-task-class)))))
    (upcase (read-char-choice
             (format "Rank class: %s " (mapconcat label classes " "))
             (append classes (mapcar #'downcase classes))))))

;; Comparison UI. Instead of a blocking minibuffer prompt (which would keep
;; the previews from being scrolled or searched), the answer keys live in a
;; minor mode of the two preview buffers, and every answer opens the next
;; pair. The previews are ordinary windows: scroll them (mouse wheel too),
;; TAB subtrees, isearch. A frame too narrow for two columns stacks them.
(cl-defstruct (org-queue-rank-session (:constructor org-queue-rank-session-create))
  root class pool (seen nil) (answers 0) pair (buffers nil) wconf
  (gains (make-hash-table :test #'equal)))

(defvar org-queue-rank--session nil
  "The running `org-queue-rank' session, or nil.")

(defvar-keymap org-queue-rank-mode-map
  "1" #'org-queue-rank-left
  "2" #'org-queue-rank-right
  "=" #'org-queue-rank-equal
  "s" #'org-queue-rank-skip
  "q" #'org-queue-rank-quit
  "?" #'org-queue-rank-help)

(define-minor-mode org-queue-rank-mode
  "Answer keys of a `org-queue-rank' comparison, active in its task previews."
  :lighter " Rank")

(defun org-queue-rank--preview (task key)
  "Read-only indirect buffer narrowed to TASK's subtree, labelled with KEY.
`clone-indirect-buffer' runs `clone-indirect-buffer-hook', where Org
decouples the clone's folding from the file's buffer, so folding here
leaves the file's own view alone. Drawers stay folded: the full body is
shown, but not the SCORE that could bias the answer."
  (let* ((m (org-queue-task-marker task))
         (buf (with-current-buffer (marker-buffer m)
                (clone-indirect-buffer
                 (format "*rank %c: %s*" key (org-queue-task-title task)) nil))))
    (with-current-buffer buf
      (widen)
      (goto-char m)
      (org-narrow-to-subtree)
      (org-fold-show-subtree)
      (org-fold-hide-drawer-all)
      (setq buffer-read-only t
            truncate-lines nil
            header-line-format (format " %c │ %s   [%s]" key
                                       (org-queue-task-title task)
                                       (org-queue-task-file task)))
      (visual-line-mode 1)
      (org-queue-rank-mode 1))
    buf))

(defun org-queue-rank--kill-previews (s)
  "Kill the preview buffers of session S."
  (dolist (b (org-queue-rank-session-buffers s))
    (when (buffer-live-p b) (kill-buffer b)))
  (setf (org-queue-rank-session-buffers s) nil))

(defun org-queue-rank-help ()
  "Show the answer keys and progress of the ranking session."
  (interactive)
  (let ((s (or org-queue-rank--session (user-error "No ranking session"))))
    (message "[#%c] tasks: %d, answers: %d%s.  Which matters more?  1 left   2 right   = equal   s skip   q stop and save"
             (org-queue-rank-session-class s)
             (length (org-queue-rank-session-pool s))
             (org-queue-rank-session-answers s)
             (if (>= (apply #'min (mapcar #'org-queue-task-n
                                          (org-queue-rank-session-pool s)))
                     org-queue-rank-enough)
                 (format " (every task compared %d+ times, fine to stop)"
                         org-queue-rank-enough)
               ""))))

(defun org-queue-rank--show (s)
  "Open the next pair of session S in two windows, left and right.
The class's tasks are collected afresh each time, so changes saved to the
files meanwhile (tasks closed, added, re-classed, scores) are taken in."
  (org-queue-rank--kill-previews s)
  (setf (org-queue-rank-session-pool s)
        (let ((default-directory (org-queue-rank-session-root s)))
          (mapcar (lambda (x) (org-queue-rank--with-gain s x))
                  (cl-remove-if-not
                   (lambda (x) (= (org-queue-task-class x) (org-queue-rank-session-class s)))
                   (org-queue-rank--tasks)))))
  (if (< (length (org-queue-rank-session-pool s)) 2)
      (progn (org-queue-rank--end t)
             (message "Class %c has fewer than two open tasks now"
                      (org-queue-rank-session-class s)))
    (org-queue-rank--show-pair s)))

(defun org-queue-rank--show-pair (s)
  "Pick the next pair from the pool of session S and display it."
  (let* ((pair (org-queue-rank--pair (org-queue-rank-session-pool s)
                                  (org-queue-rank-session-seen s)))
         (left (org-queue-rank--preview (car pair) ?1))
         (right (org-queue-rank--preview (cdr pair) ?2))
         (main (get-largest-window)))       ; not a side/dedicated window
    (setf (org-queue-rank-session-pair s) pair
          (org-queue-rank-session-buffers s) (list left right))
    (when main (select-window main))
    (delete-other-windows)                  ; side windows (treemacs) stay
    (set-window-buffer nil left)
    (set-window-buffer (if (>= (window-total-width) 80)
                           (split-window-right)
                         (split-window-below))
                       right)
    (org-queue-rank-help)))

(defun org-queue-rank--record (result)
  "Answer the shown pair with RESULT: 1.0, 0.0, 0.5, or nil to skip it."
  (let* ((s (or org-queue-rank--session (user-error "No ranking session")))
         (pair (org-queue-rank-session-pair s)))
    (when result
      (org-queue-rank--answer s (car pair) (cdr pair) result)
      (cl-incf (org-queue-rank-session-answers s)))
    (push (cons (org-queue-task-key (car pair)) (org-queue-task-key (cdr pair)))
          (org-queue-rank-session-seen s))
    (org-queue-rank--show s)))

(defun org-queue-rank-left ()  "Left task matters more."  (interactive) (org-queue-rank--record 1.0))
(defun org-queue-rank-right () "Right task matters more." (interactive) (org-queue-rank--record 0.0))
(defun org-queue-rank-equal () "Both matter equally."     (interactive) (org-queue-rank--record 0.5))
(defun org-queue-rank-skip ()  "Skip this pair."          (interactive) (org-queue-rank--record nil))

(defun org-queue-rank--end (restore)
  "End the ranking session and write its answers; with RESTORE, bring
back the window layout. Should the write fail, the session stays, its
answers kept: `M-x org-queue-rank-quit' tries again."
  (let ((s org-queue-rank--session))
    (when s
      (org-queue-rank--kill-previews s)
      (pcase-let ((`(,written . ,lost) (org-queue-rank--flush s)))
        (setq org-queue-rank--session nil)
        (when restore
          (set-window-configuration (org-queue-rank-session-wconf s)))
        (message "Class %c: answers: %d; SCORE written to %d task(s)%s"
                 (org-queue-rank-session-class s) (org-queue-rank-session-answers s) written
                 (if (> lost 0)
                     (format "; %d task(s) changed on disk meanwhile, left alone" lost)
                   ""))))))

(defun org-queue-rank-quit ()
  "Stop ranking, write the answers, and restore the windows as they were."
  (interactive)
  (org-queue-rank--end t))

(defun org-queue-rank--end-on-exit ()
  "Write the answers of a session still open when Emacs is left."
  (org-queue-rank--end nil))
;; Depth -90: before Org's own exit functions, whatever the load order.
;; After `org-persist-write-all' has run, editing an Org buffer fails
;; (wrong-type-argument stringp nil), and the answers would be lost.
(add-hook 'kill-emacs-hook #'org-queue-rank--end-on-exit -90)

(defun org-queue-rank ()
  "Rank the open tasks of one priority class of the project, pairwise."
  (interactive)
  (org-queue-rank--end nil)                ; a session left open without `q'
  (let ((tasks (org-queue-rank--tasks)))
    (unless tasks
      (user-error "No open tasks in project %s"
                  (project-root (project-current t))))
    (let* ((class (org-queue-rank--read-class tasks))
           (pool (cl-remove-if-not (lambda (x) (= (org-queue-task-class x) class))
                                   tasks)))
      (when (< (length pool) 2)
        (user-error "Class %c has fewer than two open tasks" class))
      (setq org-queue-rank--session
            (org-queue-rank-session-create
             :root (project-root (project-current t))
             :class class :pool pool :wconf (current-window-configuration)))
      (org-queue-rank--show org-queue-rank--session))))

(defun org-queue-priority-drop-score (orig &rest args)
  "Around `org-priority': drop SCORE/SCORE_N when the task changes class."
  (let ((before (save-excursion
                  (and (ignore-errors (org-back-to-heading t) t)
                       (org-queue-entry-class)))))
    (prog1 (apply orig args)
      (save-excursion
        (when (and before
                   (ignore-errors (org-back-to-heading t) t)
                   (/= before (org-queue-entry-class)))
          (org-entry-delete nil "SCORE")
          (org-entry-delete nil "SCORE_N"))))))
(with-eval-after-load 'org
  (advice-add 'org-priority :around #'org-queue-priority-drop-score))

(provide 'org-queue)

;;; org-queue.el ends here
