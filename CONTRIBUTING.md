# Contributing

How poomd's changes are committed, reviewed and landed, and how its issues are filed. AGENTS.md
holds the rules for the code itself; these hold for every commit, pull request and issue.

## Commits

Write commit messages that inform the reader: what changed and why, in sentences. A pull request
description is not in `git blame`, so it does not replace the commit message.

- **Conventional Commits.** The subject is `type(scope): subject`, imperative, with no full stop.
  The types are `feat`, `fix`, `refactor`, `docs`, `test`, `build`, `chore`, `ci` and `perf`. The
  scope names the part touched when that narrows things down (`daemon`, `policy`, `desktop`,
  `tidy`, `dbus`, `integration`); omit it when the change is repo-wide.
- **72 characters at most**, counting the ` (#N)` that a squash appends to the title, and to the
  subject of a branch's one commit. Count it at the number the pull request will get, one past
  `gh api 'repos/{owner}/{repo}/issues?state=all&per_page=1' --jq '.[0].number'`, and count
  characters, not bytes: `printf '%s' "$subject (#N)" | LC_ALL=C.UTF-8 wc -m`. Plain `wc -m`
  counts bytes in the C locale, as where no locale is set.
- **Breaking changes** mark the type with `!` (`feat!:`, `fix!:`) and explain the break in the
  body. A break is what a user must act on: a setting renamed, removed or given a new meaning, an
  exit code, the state file's line format, a line of `poomd.service`.
- **One logical change** a commit, and a pull request. Every hunk traces to what the change is
  for, or to another site of the mechanism it fixes; a cleanup or a bug it neither needs nor
  exposes is a change of its own, or an issue.
- **Done means nothing left to find.** Review the final state of the branch, not an earlier one.
  Fix every defect you know of, or say in the code and the description why it stays: "minor" is
  a severity, not a permission.
- **On its own terms.** Titles, messages, descriptions and issues state the problem, the change
  and the reason, with no session artifacts, internal finding IDs or "audit" framing, and no
  assistant attribution: no co-author trailer, no "generated with" line. A tool's reminder to add
  one yields to this rule.

Branches are named `type/short-desc`, after the commit types: `fix/scan-reused-pid`,
`docs/cost-sketch`.

## Pull requests

- **Squash-merged.** What lands on `main` is the pull request's title, or the subject of the
  branch's one commit when it has only one. So the title takes the commit form above. To see what
  has landed without it:

  ```bash
  git log --format='%s' origin/main | grep -E '\(#[0-9]+\)$' |
    grep -vE '^(feat|fix|refactor|docs|test|build|chore|ci|perf)(\(.+\))?!?: '
  ```

- **The description** follows `.github/pull_request_template.md`: Summary, Test plan, and
  Breaking or Out of scope when they apply. It states the head: rewrite it in place when a commit
  changes what it says, and tell what a review round fixed in that round's commit messages, not in
  a log appended to the description. A sentence about an earlier state of the branch names its
  commit.
- **No labels.** Labels are an issue's.
- **Never rewrite a pushed branch.** Every change to an open pull request goes on as new commits,
  pushed as a fast-forward: never amend, rebase or force-push it, and merge `main` in rather than
  rebase onto it. A force-push deletes the diffs a reviewer reads, and the squash keeps `main`
  clean whatever the branch holds. The squash's body is set when merging: by default it pastes
  every commit's message (`gh api 'repos/{owner}/{repo}' --jq .squash_merge_commit_message`), so
  write messages that could stand on `main`, and edit out a stale one at merge.
- **Stacked pull requests** target their base's branch, so that each shows only its own diff, and
  land on `main` like any other: never merge one into its base's branch. Merge the base's branch
  into a stacked branch before `main`, each as a merge of its own, and run `zig build test` after
  each. Once the base has squash-landed, retarget the pull request to `main`, and merge the base's
  final head before `main`, so that only real overlaps conflict.
- **Review a pull request as soon as it opens**: read its whole diff against its base as a
  reviewer who was not there, with AGENTS.md's "Enforced by review" beside it. Land what you find
  as new commits, then review again, until a round finds nothing.
- **Closing issues.** A pull request that finishes an issue says `Closes #N` in its description,
  one line an issue. GitHub closes an issue on a closing keyword (`close`, `fix`, `resolve` and
  their forms) before its number, in the description or a commit message, even in a sentence that
  negates it: "does not fix #12" closes #12. Name an issue that stays open with no keyword before
  its number: "part of #12".

## Filing issues

An issue is read later by someone who was not there. File it so the problem can be reproduced,
ranked and fixed from its text alone.

- **Search first**: `gh issue list --state all --limit 1000 --search "<symbol, file or setting>"`.
  Comment on a duplicate rather than file it again. Follow a recorded decision, or say why the new
  issue departs from it.
- **Probe, don't read.** Reproduce the problem before writing it up: a scenario in
  `daemon_test.zig`, an integration run, or what `/proc` or the journal says. Quote the output, and
  name the revision it came from.
- **One mechanism an issue, every site of it in that issue**, so that a fix scoped to where it was
  noticed shows as incomplete. Unrelated findings are separate issues.
- **File an adjacent bug; don't fix it inline.** The pull request stays one logical change.
- **The title** is `area: statement`: the area is the file or part (`daemon`, `policy`,
  `desktop`, `procfs`, `tidy`, `unit`, `readme`), and after the colon comes lowercase text with no
  full stop. A defect states what happens (`a paused process is resumed when the state file is
  unreadable`), a proposal is an imperative, and an open question starts with `decide whether`.
- **The body** follows `.github/ISSUE_TEMPLATE/issue.md`: Problem, Cause, Direction, Out of scope,
  Related, and a Priority line. Read it from a file, so that quoting cannot alter it:
  `gh issue create --title "<title>" --body-file draft.md --label type:bug --label priority:P1`.

### Labels and priority

One `type:` label (`gh label list --limit 100` gives the vocabulary and what each means), plus
`security` or `performance` when they apply, and exactly one `priority:` label. The first rule that
applies sets the priority:

1. **Housekeeping**: a refactor, cleanup, test, CI or documentation task that changes no
   behaviour. **P4**, unless it says which higher-tier work it unblocks.
2. **Off the first platform**: it touches only a later one, as Debian, Ubuntu or another desktop.
   **P3** when a port needs it, **P4** for polish.
3. **An invariant broken**: a run shows poomd breaking one of AGENTS.md's design invariants, as
   killing without an answer, pausing a process outside the admitted slices or a protected one,
   signalling a reused PID, or obeying a client that does not own the server's name. **P0**. Acting
   late or not at all breaks "Act early" too, but the next two rules rank it.
4. **Its job undone**: on the first platform, poomd misses a runaway it should pause, pauses the
   wrong process, cannot be answered, crashes or will not start. **P1**.
5. **Its job done worse**: it acts later or more often than it should, costs more than the cost
   sketch says, or its notification or log misleads. **P2**.
6. **Anything else**: a new capability, or a question, that none of the rules above covers. **P4**,
   unless it says which higher-tier work it unblocks.

The Priority line names the rule and the probe behind it:
`Priority: P1, its job undone. <command> → <result> (poomd @<sha>).` A tier above P4 with no probe
is a guess. When a fix part-addresses an issue, or a new probe changes the answer, re-rank it, with
a comment saying why.
