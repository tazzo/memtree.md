# memtree.md Architecture

## 1. The 3-Level Hierarchy

Every folder managed by `memtree.md` follows three fixed top levels in lowercase **`kebab-case`**:

```text
/<domain>/<topic>/<item>/
```

| Level | Name | Allowed contents | Examples |
| --- | --- | --- | --- |
| 1 | **Domain** | `META.md` (and optional `index.md` / `INDEX.md`) only | `life/`, `work/`, `learning/`, `tech/` |
| 2 | **Topic** | `META.md` (and optional `index.md` / `INDEX.md`) only | `life/home/`, `work/clients/`, `tech/ops/` |
| 3 | **Item** | `META.md` + all real content, assets, subfolders | `work/clients/acme-corp/`, `tech/ops/memory/` |
| 4+ | *(free)* | Completely free internal structure; no `META.md` required | `.../assets/`, `.../notes/`, `.../archive/` |

Why no numeric limits (unlike strict Johnny Decimal)?
- Humans and agents can add topics or items freely without renumbering old links.
- Lowercase `kebab-case` stays URL-safe, shell-safe, and case-collision-free across Linux, macOS, and Windows.
- Levels 1–2 remain tiny metadata routers so agents can scan `index.md` quickly without flooding context.
- **Level-3 entry points:** Each `Item` should include a concise `README.md` summarizing purpose, current status, and key files (shown inline by `index.html`). When an item grows deep or complex, maintain a local `INDEX.md` inside it.

## 2. Direct Placement & Lifecycle Status

- **Direct placement:** Every new note goes straight into its `<domain>/<topic>/<item>/` home. If a topic does not exist yet, create it with its `META.md`.
- **In-place status:** Completed or paused items stay right where they belong with `status: archived` or `status: paused` in their Level-3 `META.md`. Compacted memory history lives inside `<ops_dir>/memory/archive/`.

## 3. `META.md` Specification

Every directory at Levels 1–3 must include a `META.md` file:

```markdown
---
status: active
---
# Human-Readable Title
One or two concise sentences describing what lives here and why it matters.
```

Rules:
- YAML frontmatter (`status:`) is optional and primarily used on Level-3 items (`active`, `paused`, `archived`, `reference`). Defaults to `active` for Level-3 items.
- The first non-empty paragraph after `# Title` is extracted by `indexer.sh` as the single-line directory description.
- Directories deeper than Level 3 do **not** require `META.md`.

## 4. `.memtree.conf` Configuration

An optional, plain `key=value` file at vault root (never executed as shell code):

```ini
vault_title=my-vault
language=en
ops_dir=tech/ops
exclude_dirs=.git,.github,.worktrees
browse_dirs=
allow_files_dirs=
ignore_missing_meta_dirs=
compaction_days=14
explorer_max_depth=6
embed_max_kb=150
embed_total_max_mb=4
```

| Key | Default | Description |
| --- | --- | --- |
| `vault_title` | Vault folder name | Displayed in `index.md` and `index.html` |
| `language` | `en` | Preferred language for vault content, `META.md`, logs, `STATE.md`, and `SUMMARY.md` |
| `ops_dir` | `tech/ops` | Relative path to the `ops` topic containing `rules/` and `memory/` |
| `exclude_dirs` | `.git,.github,.worktrees` | Comma-separated root-relative directory names completely skipped by `indexer.sh` |
| `browse_dirs` | *(empty)* | Comma-separated externally managed root directories (e.g. `backlog`) shown and readable in `index.html`, exempt from `META.md` / Level 1–2 lint; empty subdirectories are skipped automatically so the tree matches Git clones |
| `allow_files_dirs` | *(empty)* | Comma-separated governed paths (matches exact path or subtree) allowed to hold content files at Levels 1–2 without triggering `CONTENT_AT_LEVEL_*` |
| `ignore_missing_meta_dirs` | *(empty)* | Comma-separated governed paths (matches exact path or subtree) exempt from `MISSING_META` / `EMPTY_META` errors |
| `compaction_days` | `14` | Age threshold (days) for daily log compaction reminders |
| `explorer_max_depth` | `6` | Max folder depth included in the lazy-rendered `index.html` explorer (`index.md` & `META.md` checks always stay at Levels 1–3) |
| `embed_max_kb` | `150` | Max size per Markdown note bundled into `memtree-docs.js` for offline `file://` preview |
| `embed_total_max_mb` | `4` | Total size cap for the offline `memtree-docs.js` Markdown bundle |

## 5. Memory Lifecycle & Compaction

Inside `<ops_dir>/memory/`:
- **`STATE.md`**: Current facts and active priorities only. Updated in place; not a chronological log.
- **`logs/YYYY-MM-DD-<agent>.md`**: Short-term chronological notes, one file per agent per day.
- **`SUMMARY.md`**: Rolling history. Logs older than `compaction_days` are appended as 1–2 concise summary lines per file. Inside a Git repo, compacted logs are deleted from `logs/` (Git preserves full history). **Without Git, move them to `archive/` instead of deleting them.**
- **`archive/`**: Overflow destination when `SUMMARY.md` exceeds ~60 lines (oldest tail moved here), and safe destination for compacted logs when Git is not present.

## 6. Cross-Harness Pointer Files

Every initialized vault creates one source of truth (`AGENTS.md`) plus thin pointer files so different AI coding assistants pick up the same rules automatically without duplication:

| File | Read by |
| --- | --- |
| `AGENTS.md` | Codex, Cursor, OpenCode, Windsurf, and any `agents.md`-compatible agent |
| `CLAUDE.md` (`@AGENTS.md`) | Claude Code (native import) |
| `GEMINI.md` | Gemini CLI and Antigravity |
| `.github/copilot-instructions.md` | GitHub Copilot / VS Code |
