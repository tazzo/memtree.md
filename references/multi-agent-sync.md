# Multi-Agent Sync & Conflict Rules

`memtree.md` is designed so multiple agents on different machines can share one Git repository with minimal friction.

## 0. Git Presence & Backup Modes

During `init`, check whether `git` is installed, whether the folder is a Git repository, and whether an online remote is configured:

| State | Behavior |
| --- | --- |
| **Git repo + online remote** | Recommended. Use `pull --rebase --autostash`, commit, and push so history is backed up and shared across machines. |
| **Git repo, local-only (no remote)** | Works fine for single-machine history via local commits. **Warn the user clearly** that without an online remote (GitHub, GitLab, Gitea, etc.), losing the machine or disk also loses the history. |
| **`git` installed, not a repo yet** | Offer to run `git init -b main` (`--git-init`) and optionally attach a remote. |
| **`git` not installed** | Works safely without versioning, **but never delete logs older than `compaction_days` during compaction**—move them into `<ops_dir>/memory/archive/` instead. |

## 1. Agent Identity Slug
- Every agent resolves its lowercase `kebab-case` name from the `AGENT_NAME` environment variable or its runtime context (e.g., `claude`, `codex`, `workstation`, `laptop-agent`, `research-bot`).
- If the name is genuinely unknown on first run, **ask the user before writing the first daily log**.

## 2. Why Per-Agent Daily Logs?
Instead of every agent appending to the same `YYYY-MM-DD.md` file:
```text
<ops_dir>/memory/logs/2026-12-22-claude.md
<ops_dir>/memory/logs/2026-12-22-codex.md
<ops_dir>/memory/logs/2026-12-22-workstation.md
```
Concurrent work on the same day produces zero merge conflicts while keeping history readable in chronological order.

## 3. Shared Files
- **`<ops_dir>/memory/STATE.md`**: Single shared snapshot of live facts. Always pull immediately before editing, update only what changed, and sign notable entries (`— <agent>`).
- **`<ops_dir>/memory/SUMMARY.md`**: Append-only compacted summary for logs older than `compaction_days` (default `14`).

## 4. Standard Git Workflow
1. **Before editing:** `git pull --rebase --autostash`
2. **Keep commits small and focused.** Never commit secrets.
3. **Before pushing:** `git pull --rebase --autostash && git push` (never force-push).

## 5. Deterministic Conflict Resolution
| File(s) | Strategy |
| --- | --- |
| `index.md`, `index.html`, `graph.html`, `.index-timestamp`, `indexer-errors.log`, `link-errors.log` | Never merge manually. Accept either side (`--ours` / `--theirs`) and re-run `./indexer.sh`, `./check-links.sh`, and `./graph.sh`. |
| `<ops_dir>/memory/logs/YYYY-MM-DD-<agent>.md` | Usually conflict-free; if conflicted, merge additively keeping entries from both sides. |
| `<ops_dir>/memory/STATE.md` | Reconcile against actual current state; never silently drop another agent's recent update. |
| `<ops_dir>/memory/SUMMARY.md` | Merge additively in chronological order. |
