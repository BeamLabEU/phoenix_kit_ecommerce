# dev_docs

Notes for people and agents working on this repository: reviews, plans,
handoffs. Nothing here is published: the Hex package is built from `lib`,
`priv`, `mix.exs`, `README.md`, `CHANGELOG.md` and `LICENSE`. The layout is
PhoenixKit core's (`phoenix_kit/dev_docs/README.md`), so a reviewer who works
on both finds things in the same place.

## Where a document goes

| Folder | What | Name |
|--------|------|------|
| `pull_requests/` | One folder per pull request, and nothing else. The only folder with a year level. | `{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
| `release_reviews/` | A review of everything since the last release, made before the next one. | `{version}/{AGENT}_REVIEW.md` |
| `reviews/` | Every other review: direct commits, a batch of merges, a topic, a week. | `{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |
| `handoffs/` | A note for whoever picks the work up next: a session handoff, a bug report or a spec sent by a host application or a module. | `{YYYY-MM-DD}-{topic}.md` |
| `plans/` | The design of a change, written before or during it, and research behind a decision. | `{YYYY-MM-DD}-{topic}.md` |
| `investigations/` | The diagnosis of one bug or failure mode. | `{YYYY-MM-DD}-{topic}.md` |
| `audits/` | A pattern checked across the whole codebase at one date. | `{YYYY-MM-DD}-{topic}-audit.md` |
| `guides/` | How the module works, for contributors. `AGENTS.md` links to them. | see below |

A folder is made when its first document is written.

`todos.md` is the one file kept directly in `dev_docs/` beside this one: open
items that are not ready for a `# TODO` in the code. Everything else goes into
a folder; a note that fits no folder is a handoff.

**One difference from core:** the two guides here are living references that
`AGENTS.md`, the code and the reviews cite by name, so they keep undated names
(`guides/engineering-reference.md`, `guides/storefront.md`). A new guide takes
core's `{YYYY-MM-DD}-{topic}.md`.

## Reviews

- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`,
  `GROK_REVIEW.md`, …) and never edits another agent's. Agents reviewing the
  same thing share the folder. `FOLLOW_UP.md` beside them records how each
  finding was resolved.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`,
  `NITPICK`.
- **A release review** is filed under the version it is for:
  `release_reviews/0.19.0/`. The folder is made by the first review of that
  release and used by every agent reviewing it. When the same agent reviews the
  same release a second time, the later file carries the date:
  `CODEX_REVIEW_2026-11-21.md` (or a new section in its own file).
- **A review with no release and no single PR** is filed by the day of the
  review: `reviews/2026-10-21-prs-94-105/`. No year level: only
  `pull_requests/` has enough entries to need one.
- **A review of several PRs at once** writes one file per PR under
  `pull_requests/`, and its summary under `reviews/`. The multi-PR reviews
  written before this layout (2026-10 and 2026-11) are kept whole in
  `reviews/`.
- **A review is written to its file, not only said in the chat.** A review
  that fixed things names the commits.

## Moving a document

`git mv` it, then `git grep` the old path and fix every link: other reviews,
plans, `CHANGELOG.md`, `AGENTS.md`, the engineering guide, and comments in
`lib/` and `test/` (the catalogue plan is cited from a dozen moduledocs).

The reorganisation of 2026-12-20 moved:

| From | To |
|------|----|
| `pull_requests/2026/0.5.0-release-sweep/` | `release_reviews/0.5.0/` |
| `pull_requests/2026/0.12.0-release/` | `release_reviews/0.12.0/` |
| `pull_requests/2026/2026-11-29-since-0.15.0-review/` | `release_reviews/0.16.0/` |
| `pull_requests/2026/week-2026-12-05-review/` | `release_reviews/0.17.0/` |
| `pull_requests/2026/week-2026-09-13-review/` | `reviews/2026-09-13-weekly/` |
| `pull_requests/2026/0.5.17-release-recheck/` | `reviews/2026-10-05-releases-0.5.14-0.5.17-recheck/` |
| `pull_requests/2026/2026-10-13-prs-84-88-review/` | `reviews/2026-10-13-prs-84-88/` |
| `pull_requests/2026/2026-10-21-prs-94-105-review/` | `reviews/2026-10-21-prs-94-105/` |
| `pull_requests/2026/2026-10-22-prs-106-107-review/` | `reviews/2026-10-22-prs-106-107/` |
| `pull_requests/2026/2026-10-24-merged-prs-recheck/` | `reviews/2026-10-24-merged-prs-recheck/` |
| `pull_requests/2026/2026-11-11-recent-changes/` | `reviews/2026-11-11-recent-changes/` |
| `specs/catalogue-as-shop-product-list.md` | `plans/2026-09-05-catalogue-as-shop-product-list.md` |
| `agentic_commerce_acp_research.md` | `plans/2026-06-14-agentic-commerce-acp-research.md` |
