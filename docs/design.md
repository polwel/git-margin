# Margin — design notes

A forge-independent code review system that stores review state in git itself, as a parallel DAG of signed commits.

## Motivation

GitLab/GitHub MRs/PRs have two problems worth solving:

1. The web UI is the primary interface, with editor integrations as a poor afterthought.
2. History rewriting (rebases, amends) destroys the diff view: comments orphan, the "what changed since you last looked" question becomes unanswerable.

The hypothesis: if review state lives in git itself, both problems become tractable. The review is portable, scriptable, diffable, and survives rebases because identity is decoupled from commit SHA.

## Core design

### Two parallel DAGs

The **code DAG** is the existing git history of the project — branches, tags, refs under `refs/heads/`, `refs/tags/`.

The **review DAG** is a separate set of commits under `refs/reviews/<id>`. These commits are not reachable from any code branch. Tools like `git log main`, `git bisect`, `git blame` are unaffected by review activity.

Cross-references are **asymmetric**: review commits point at code commits (via parent links), but code commits never reference review commits. This means:
- The code repo is unpolluted; devs who don't fetch review refs see exactly what they see today.
- The server retains code commits referenced by reviews (via review refs), even after force-pushes obliterate them from branches. Force-pushed-away commits remain reviewable.
- `refs/reviews/*` is not in the default fetch refspec. Devs opt in per-review.

### Event types

A review is a chain of events, each a signed commit in the review DAG.

**Structural events** are encoded in the commit graph itself (parents, author, timestamp) with minimal payload in the tree:

- **Review root**: the first commit of a review. Single parent: the code commit the review starts from (the base).
- **Push**: developer pushes a new revision of the code. Two parents: `[previous review event, new code tip]`. The chain of push events, walked first-parent, defines the revision history.
- **Close/merge**: terminal event. Records how the review ended (merged, abandoned).

**Content events** are encoded as files in the review-commit's tree:

- `review.json` — title, description, target branch, etc. Mutable by author.
- `threads/<thread_id>.json` — one file per comment thread. Append-only event list inside.
- `approvals/<author_handle>.json` — one file per reviewer, recording their verdict on each revision.
- `ci/<source>/<pipeline_id>.json` — terminal CI outcomes posted by bots (no "running" status).

**File-per-entity is load-bearing**: it means git's native merge handles concurrent writes to different entities automatically. Two reviewers commenting on different threads produce non-conflicting commits.

### Change IDs

Every commit under review carries a `Change-Id: <id>` trailer in its message. Inspired by Gerrit's mechanism, but unlike Gerrit:

- Multi-commit reviews are first-class. A review references a *range* of commits, each with its own change ID.
- A `commit-msg` hook handles trailer creation.

**The hook's rules** are minimal:
1. If the message has no Change-Id trailer: generate a random 128-bit ID, append.
2. If it has one: leave it alone. (Survives amend, rebase, cherry-pick, revert — all of which preserve the message text by default.)
3. If it has multiple (squash/fixup combined two commits): error, force the user to resolve.
4. Skip merge commits entirely.

Crucially, **the hook does not strip Change-Ids on cherry-pick or revert**. Two reviews sharing a change ID is benign in this model (threads are stored per-review-ref, so they don't collide). Letting the user decide whether to regenerate is less destructive than stripping by default.

**Fallback for hook-bypassing tools** (some IDE git integrations skip hooks): the review system can maintain a sidecar mapping from commit SHA to change ID in its own state, so commits without trailers still have stable identity within the review. The CLI can offer to add trailers retroactively on amend/rebase.

### Comment anchoring

Threads anchor to `(change_id, blob_sha, line)`, not `(commit_sha, file, line)`.

- `change_id` survives rebases.
- `blob_sha` is content-addressed; if the file is unchanged across rebases, the blob is the same, and the comment relocates automatically.
- When the blob is gone from the current revision (the file was edited), the display layer marks the thread "outdated" and shows it against its original anchor with a link.
- A `relocate` event can be appended to a thread to manually update its anchor when the heuristic fails.

Comment threads on commit messages anchor to `(change_id, line_in_message)` since there's no blob.

### Interdiff via range-diff

When the author rebases or amends, the diff between revisions N and N+1 is computed via `git range-diff` semantics, **with change IDs making the commit-matching exact rather than heuristic**. Range-diff guesses which commits in two ranges correspond; change IDs answer it definitively.

For commits that don't match (added, dropped, split, merged), the UI shows them as added/dropped explicitly rather than smearing their changes across the diff.

### Signatures and trust

Every event commit is signed (GPG or SSH signing — git supports both). Verification is client-side:
- The signature attests to who wrote the event.
- "Editing someone else's comment" produces a commit signed by the editor, claiming to modify content authored by someone else; the display layer rejects such edits.
- Approvals are signed; tampering is visible.

Server-side hooks (on `refs/reviews/*`) enforce:
- Fast-forward only (no force-push of review refs).
- All commits signed.
- Signature author matches event payload's claimed author.
- Event structure is valid.

This makes "the server is the truth" enforceable without trusting the server: anyone with a clone can verify the same properties.

### Stale approvals

When a new revision is pushed, prior approvals are by definition on older revisions. The review system records this faithfully (every approval references the revision it was for) but **does not prescribe** what should happen at merge time. Whether a stale approval blocks merge is a policy decision for whoever performs the merge, not a property of the data model.

## Architecture

Layered, with each layer depending only on those below:

1. **Data model** — git object structure, file formats, change-ID semantics.
2. **Core operations** — pure functions over the model: load review, append event, resolve thread anchor, compute range-diff between revisions.
3. **Workflows** — composed user-meaningful operations: create review, push revision, post comment, approve.
4. **Interfaces** — CLI, GitLab bridge, editor plugins, optional daemon.

**Library/binary split**: layers 1–3 are a library. Every interface is a thin shell around it.

**Language**: Rust, using `gitoxide` for git operations. Rationale: performance, mature git bindings, good story for both CLIs and daemons, and the project's owner has existing fluency.

### Repo layout

```
crates/
  core/              # data model + core operations
  workflows/         # user-meaningful operations
  cli/               # margin CLI binary
  daemon/            # optional, for editor integration
  gitlab-bridge/     # the read interface for non-tool-users
editors/
  vscode/            # TypeScript
  jetbrains/         # Kotlin
  neovim/            # Lua
hooks/
  commit-msg         # the Change-Id hook
docs/
  protocol.md        # editor protocol spec
  data-model.md      # file formats, event types
```

`core` and `workflows` can be one crate initially; split later if it helps compile times.

### The GitLab bridge: load-bearing, not optional

There is no static-site renderer and no local browser UI. The **GitLab MR view is the browser interface for the review**, populated by a one-way mirror bridge:

- **yours → GitLab**: events in the review DAG are mirrored as GitLab comments. The bot posts as itself with claimed authorship in the comment body (`**@alice** wrote: ...`). Each mirrored comment carries an HTML-comment marker (`<!-- margin-mirror: event=<id> -->`) for loop prevention and diagnostics.
- **GitLab → yours**: GitLab comments are *observed* (not synced as authoritative state) and synthesized as bot-signed events in the review DAG with `source: gitlab` and `claimed_author: <gitlab_user>`. This is conceptually one-way: GitLab is a read-only observation source, never an authoritative write.

Threads are mirrored as **MR-level (top-level) discussions on GitLab**, with the anchor encoded textually in the comment body (`[foo.rs:47, revision 3]`). This avoids GitLab's positional re-anchoring after force-pushes (which fights the change-ID anchoring). The visual cost is loss of inline display in the diff view; the design cost is much lower. Diff-anchored mirroring can be added later if needed.

CI integration: bots post `ci_outcome` events to the review DAG only on terminal status (success, failure, cancelled). No "running" events. Running status is the forge's responsibility to display live.

The bridge is a separate process with its own state (`~/.config/margin/gitlab-bridge.toml` and a local state file). Polling-based initially; webhooks later if latency matters.

### Editor integration

Not LSP (LSP has no notion of revisions, threads, or review state). But the **LSP-style transport** (JSON-RPC over stdio, editor-managed subprocess lifecycle) is reusable.

Design the protocol *as you build the first plugin*, not abstractly first. Methods will include:
- `review/listForFile(path) -> [review_id]`
- `review/threadsAtFile(review_id, path) -> [thread]`
- `review/postComment(review_id, anchor, text)`
- `review/getDiff(review_id, revision_a, revision_b) -> diff`

First plugin can shell out to the CLI; introduce the protocol once patterns are clear. The daemon mode is a perf optimization (caching parsed state) deferred until needed.

## What's deliberately out of scope

- **Bidirectional sync with GitLab.** One-way (yours canonical, GitLab observed) only. Two-way sync is its own product.
- **Static site rendering / local browser UI.** GitLab is the browser surface.
- **Per-commit-only review model (Gerrit-style).** Multi-commit reviews are first-class. A reviewer can approve a range or per-commit, but the unit is the review.
- **Review-DAG GC.** Reviews retain referenced code commits forever, by design. This is the same behavior real forges have informally; here it's explicit.
- **Reinventing CI.** CI is the forge's job. The review only records outcomes.

## Build order

1. `core` — data model, read/write primitives, change-ID logic, commit-msg hook.
2. `workflows` — create review, push revision, post comment, anchor resolution, range-diff between revisions.
3. `cli` — minimal command surface: `init`, `push`, `show`, `comment`, `diff`, `list`.
4. `gitlab-bridge` — one-way mirror so collaborators can read reviews without installing the tool.
5. First editor plugin (JetBrains, probably) — shell out to CLI initially.
6. `daemon` + protocol — when the plugin gets slow.

Steps 1–3 yield a usable tool for personal work. Step 4 unblocks sharing with others. Steps 5–6 are quality-of-life.

## Open questions to resolve during build

- **Exact event schema versioning.** File-per-entity means each file format can version independently. Decide whether to embed a `schema_version` field per file, or rely on backward-compatible parsing.
- **Identity model details.** Map between git author identity (email) and review-system identity (handle). For solo use, trivial; for shared use, needs a directory.
- **Bridge state storage location.** Local file initially; revisit if multi-machine bridges become a thing.
- **Editor protocol shape.** Defer until building the first plugin reveals real requirements.
- **What "split detected" UX looks like.** When a commit under review is split into two, the original Change-Id may be lost. Detection and user-facing warnings are CLI-layer, not hook-layer.

## Prior art to study before coding

- **git-bug** — the closest architectural cousin. Events as commits, signed identities, CRDT-ish merge semantics. Read the code before designing.
- **Gerrit** — Change-Id mechanism, interdiff, the patchset model. The model to deviate from intentionally rather than reinvent.
- **git-appraise** — uses git-notes; a counterexample of why notes are the wrong substrate here.
- **`git range-diff`** — the diff algorithm for revision comparison.
- **Phabricator Differential** — the UX target for per-commit review of multi-commit changes.

## Name

**Margin.** Reviews are marginalia on code — annotations alongside, never altering the text itself. `margin push`, `margin show`, `margin comment foo.rs:47 "..."`.
