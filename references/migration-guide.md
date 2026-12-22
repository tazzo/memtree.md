# Safe Migration Guide (Existing Non-Empty Folders)

When `memtree` is invoked in a directory that already contains files, **never move, rename, or delete anything automatically**.

## Step 1 — Ask Permission for a Read-Only Scan
Confirm with the user that you may inspect the directory read-only to draft a reorganization proposal.

## Step 2 — Read-Only Inventory
Inspect:
- Top-level entries (directories vs loose files).
- Existing docs (`AGENTS.md`, `README.md`, `CLAUDE.md`, `MEMORY.md`, etc.).
- Depth distribution and total file counts.
- Whether the directory is a Git repository (`git status`, current branch).
- System or tool directories that must stay at root (e.g., `.github/`, `backlog/`, `node_modules/`, `scripts/`).

## Step 3 — Draft a Concise Proposal
Present:
1. **Vault title & preferred language** (default title: folder name; default language: `en`).
2. **Proposed Level 1 Domains** (e.g., `life/`, `work/`, `learning/`, `tech/` — tailored to what is actually in the folder, omitting empty domains).
3. **Ops location** (e.g., `tech/ops/` or `<domain>/ops/`).
4. **Mapping table** (`old path -> new path`, lowercase `kebab-case`, noting where loose files move to Level 3).
5. **System exclusions** kept untouched at root and listed in `.memtree.conf` (`exclude_dirs=...`).
6. **Ambiguous items** needing the user's decision before moving.

Wait for explicit user approval.

## Step 4 — Execute Migration Cleanly
Only after approval:
1. **Use `git mv`** whenever inside a Git repository (use a temporary name for case-only renames on case-insensitive filesystems, e.g., `Docs` → `_tmp_docs` → `docs`).
2. **Adopt `memtree` tooling** without overwriting existing content:
   ```bash
   bash "<skill_dir>/scripts/init-memtree.sh" --target "." --adopt --title "<vault-title>" --language "<lang>" --domains "<d1,d2,...>" --ops-domain "<ops>" --exclude "<sys_dirs>"
   ```
3. **Add `META.md`** to every Level 1–3 directory.
4. **Rewrite internal relative Markdown links** in active files (leave historical archives untouched).
5. **Verify:** Run `./indexer.sh` and `./check-links.sh` until both report `0` errors. (Optionally run `./graph.sh`.)
6. **Commit cleanly** (if using Git) with a clear summary message.
