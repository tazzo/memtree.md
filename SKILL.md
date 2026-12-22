---
name: memtree
description: Initialize, navigate, maintain, and safely migrate a 3-level Markdown memory vault (`<domain>/<topic>/<item>/`) for one or more AI agents, complete with `META.md` indexing, per-agent daily logs, 14-day compaction, and relative-link validation. Use when the user asks to initialize/init a memory folder, organize notes or agent memory with memtree.md, restructure an existing folder into a 3-level hierarchy, update memory, compact old logs, or validate vault metadata and links.
license: MIT
compatibility: Requires bash and standard POSIX utilities (find, awk, sort, date). Git is recommended for history and multi-agent sync.
---

# memtree.md — Agent Skill

You are operating with **memtree.md**, a lightweight, Git-friendly, 3-level Markdown memory standard for humans and AI agents (`<domain>/<topic>/<item>/`).

- **No database, no lock-in, no vector store required.** Plain Markdown + Git + pure-Bash scripts.
- **No top-level `inbox/` or `archive/`.** Every new item goes directly into its `<domain>/<topic>/<item>/` home.
- **Single-skill structure.** Bundled scripts live in `scripts/`, starter templates in `templates/`, and detailed guides in `references/` relative to this skill directory.

---

## 1. Detect Mode on First Contact

When the user says **"init"**, **"set up memtree"**, or invokes this skill in a target directory (in any language):

1. **Check whether the target directory is empty** (ignore dotfiles such as `.git`, `.agents`, `.claude`, `.codex`, `.cursor`, `.gemini`, `.github`, `.gitignore`, `.DS_Store`).
2. **Branch immediately:**
   - **Empty directory → Mode A (Fresh Initialization)**
   - **Non-empty directory → Mode B (Safe Scan & Migration Proposal)**
   - **Already has `.memtree.conf` or `AGENTS.md` + `*/ops/memory/STATE.md` → Mode C (Daily Operation)**

---

## 2. Mode A — Fresh Initialization (Empty Directory)

Follow these steps strictly:

1. **Give a concise overview (4–5 lines max):**
   Explain that `memtree.md` organizes memory into three fixed lowercase `kebab-case` levels (`<domain>/<topic>/<item>/`), with metadata-only Levels 1–2 (`META.md`), free structure inside Level 3+, a shared `STATE.md`, conflict-free per-agent daily logs, and a 14-day compaction reminder into `SUMMARY.md`.
2. **Ask the user three brief questions before creating files:**
   - **Preferred language:** Which language should be used for writing and maintaining this vault (notes, `META.md`, logs, `STATE.md`, `SUMMARY.md`, and optionally domain/folder names)? Default is English (`en`), or any language the user prefers (e.g., Italian, Spanish, French, German). Switch to that language for the rest of the onboarding.
   - **Domains (Level 1):** Propose the four defaults — `life/`, `work/`, `learning/`, `tech/` (adapted or translated only if the user prefers) — and invite them to keep, rename, remove, or add domains.
   - **Ops domain & agent slug:** Default ops location is `tech/ops/` (or `<first-domain>/ops/` if `tech/` is removed). Ask for a lowercase `kebab-case` agent name slug only if `AGENT_NAME` env var is unset and runtime identity is unclear.
3. **Run the initializer script** bundled with this skill (`<skill_dir>/scripts/init-memtree.sh`):
   ```bash
   bash "<skill_dir>/scripts/init-memtree.sh" \
     --target "." \
     --language "<lang>" \
     --domains "life,work,learning,tech" \
     --ops-domain "tech" \
     --agent "<agent-slug>"
   ```
   Pass `--dry-run` first if the user wants to preview the tree.
4. **Orient the user & start working:**
   Show the generated directory tree in ~8 lines, mention the three generated maintenance scripts (`./indexer.sh`, `./check-links.sh`, `./graph.sh`), and ask: *"What topic or project would you like to add first?"*

---

## 3. Mode B — Existing Non-Empty Directory (Safe Scan & Proposal)

**NEVER move, rename, or delete existing files without explicit user approval.**

1. Ask whether the user wants a **read-only scan** to propose a `memtree.md` layout for the folder, and confirm their **preferred vault language** if not yet set.
2. Once approved, read `references/migration-guide.md` and run a read-only inspection (listing top-level folders, depth, file counts, existing `AGENTS.md`/`README.md`, and system exceptions like `.github/`, `backlog/`, `node_modules/`).
3. Present a concise proposal:
   - Proposed **Level 1 Domains** and **Level 2 Topics** (lowercase `kebab-case`).
   - Exact **mapping table** (`old path -> new path`).
   - **Excluded system directories** (kept untouched at root and added to `exclude_dirs` in `.memtree.conf`).
   - Any ambiguous files needing the user's call.
4. **Wait for explicit approval.** Only after approval:
   - Move files (`git mv` when inside a Git repository).
   - Copy starter scripts/config/templates (`init-memtree.sh --adopt`), leaving existing content untouched.
   - Create `META.md` for every Level 1–3 directory.
   - Rewrite broken internal relative links (never touch historical archive folders).
   - Run `./indexer.sh` and `./check-links.sh` until both report `0` errors.

---

## 4. Mode C — Daily Operation (Initialized Vault)

### Boot Order (Read Only What You Need)
1. **Identity:** Check `AGENT_NAME` env var or runtime context for your `kebab-case` agent slug. If genuinely unknown, ask the user before writing your first log.
2. **Rules:** Read every file inside `<ops_dir>/rules/` (starting with `golden-rules.md`).
3. **Current State:** Read `<ops_dir>/memory/STATE.md` for live facts, active focus, and key paths.
4. **Recent Context:** Read the last 2–3 days of files in `<ops_dir>/memory/logs/`.
5. **Navigation Map:** Consult `index.md` before searching broadly. (Read `SUMMARY.md` and `archive/` **only on demand** for older history.)

### Rules You Must Maintain
- **Levels 1–2 hold metadata only** (`META.md`, optional `index.md`/`INDEX.md`). All content lives at Level 3 (`<domain>/<topic>/<item>/`) or deeper, where internal layout is completely free.
- **Lowercase `kebab-case`** for all folders at Levels 1–3.
- **New Level 1–3 directory?** Create its `META.md` immediately and run `./indexer.sh`.
- **Moved or renamed Markdown files?** Run `./check-links.sh` and fix reported broken links.
- **Per-agent daily logs:** Write to `<ops_dir>/memory/logs/YYYY-MM-DD-<agent>.md` so concurrent agents never overwrite each other.
- **Shared `STATE.md`:** Update in place; in Git vaults always pull with `--rebase --autostash` before editing and push after.
- **14-day compaction:** When `./indexer.sh` flags logs older than `compaction_days` (default `14`), summarize each file into 1–2 concise bullets in `<ops_dir>/memory/SUMMARY.md` and delete the compacted log (Git preserves full history). When `SUMMARY.md` exceeds ~60 lines, move its oldest tail into `<ops_dir>/memory/archive/`.
- **Vault language:** Follow `language` in `.memtree.conf` / `golden-rules.md` consistently when creating or updating notes, `META.md`, logs, `STATE.md`, and `SUMMARY.md`.
- **Zero secrets:** Never write tokens, passwords, API keys, or private keys into vault files or logs.
- **Optional external tools:** `memtree.md` stays tool-agnostic. If the user runs a separate task tracker or site folder at root, declare it in `.memtree.conf` (`exclude_dirs=...`) so the indexer ignores it cleanly.

### Memory Update Trigger
When the user says **"update memory"** (or the equivalent phrase in their preferred language):
1. Pull latest changes if in a Git repo (`git pull --rebase --autostash`).
2. Update `<ops_dir>/memory/STATE.md` if current facts/status changed.
3. Append a concise signed entry to `<ops_dir>/memory/logs/YYYY-MM-DD-<agent>.md`.
4. Add/update durable notes inside the relevant `<domain>/<topic>/<item>/` folder.
5. Run `./indexer.sh` (and `./check-links.sh` if links/files moved); confirm `0` errors.
6. Commit in English and push (if a remote exists), leaving a clean working tree.

---

## 5. Bundled Files

- **Scripts:**
  - `scripts/init-memtree.sh` — Initializes a fresh vault or adopts an existing folder.
  - `scripts/indexer.sh` — Pure-Bash 3-level indexer (`index.md`, `index.html`, `.index-timestamp`, `indexer-errors.log`).
  - `scripts/check-links.sh` — Pure-Bash relative Markdown link validator (`link-errors.log`).
  - `scripts/graph.sh` — Lightweight interactive knowledge graph (`graph.html`).
- **References (load on demand):**
  - `references/architecture.md` — Hierarchy specification, `META.md` format, `.memtree.conf`, and compaction lifecycle.
  - `references/migration-guide.md` — Step-by-step safe migration workflow for existing non-empty folders.
  - `references/multi-agent-sync.md` — Multi-agent naming, Git sync, and deterministic conflict resolution.
