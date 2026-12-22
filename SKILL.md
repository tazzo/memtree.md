---
name: memtree
description: Initialize, navigate, maintain, and safely migrate a 3-level Markdown memory vault (`<domain>/<topic>/<item>/`) for one or more AI agents, complete with `META.md` indexing, per-agent daily logs, Git safety checks, 14-day compaction, and relative-link validation. Use when the user asks to initialize/init a memory folder, organize notes or agent memory with memtree.md, restructure an existing folder into a 3-level hierarchy, update memory, compact old logs, or validate vault metadata and links.
license: MIT
compatibility: Requires bash and standard POSIX utilities (find, awk, sort, sed, date). Git is strongly recommended for history, safe log compaction, and multi-agent sync.
---

# memtree.md — Agent Skill

You are operating with **memtree.md**, a lightweight, Git-friendly, 3-level Markdown memory standard for humans and AI agents (`<domain>/<topic>/<item>/`).

- **Just a folder—zero runtime dependencies.** Plain Markdown, Git, and pure Bash (`find`, `awk`, `sort`, `sed`, `date`). No Python, no Node.js, no database, no server required.
- **Direct 3-level placement.** Every note lands directly inside `<domain>/<topic>/<item>/`; Levels 1–2 hold metadata only, and Level 3+ stays completely free.
- **Offline explorer included.** `./indexer.sh` generates `index.html` (lazy full-depth tree + built-in Markdown/image viewer) and `memtree-docs.js` so browsing works straight from `file://`.
- **Single-skill structure.** Bundled scripts live in `scripts/`, starter templates in `templates/`, and detailed guides in `references/` relative to this skill directory.

---

## 1. Detect Mode on First Contact

When the user says **"init"**, **"set up memtree"**, or invokes this skill in a target directory (in any language):

1. **Inspect target directory & Git state** (read-only):
   - Empty check: ignore dotfiles such as `.git`, `.agents`, `.claude`, `.codex`, `.cursor`, `.gemini`, `.github`, `.gitignore`, `.DS_Store`.
   - Git check: check whether `git` is installed, whether the folder is already a Git repository, and whether a remote (e.g., `origin`) is configured.
2. **Branch immediately:**
   - **Empty directory → Mode A (Fresh Initialization)**
   - **Non-empty directory → Mode B (Safe Scan & Migration Proposal)**
   - **Already has `.memtree.conf` or `AGENTS.md` + `*/ops/memory/STATE.md` → Mode C (Daily Operation)**

---

## 2. Mode A — Fresh Initialization (Empty Directory)

Follow these steps strictly:

1. **Give a concise overview (4–5 lines max):**
   Explain that `memtree.md` is a plain folder with zero extra runtimes (just Markdown, Git, and Bash), organized in three fixed lowercase `kebab-case` levels (`<domain>/<topic>/<item>/`), with metadata-only Levels 1–2, free structure inside Level 3+, conflict-free per-agent logs, 14-day compaction into `SUMMARY.md`, and an offline interactive `index.html` + Markdown viewer.
2. **Ask briefly before creating files:**
   - **Vault title:** What name should appear in `AGENTS.md`, `STATE.md`, `index.md`, `index.html`, and `graph.html`? Default is the folder basename (e.g., `my-vault`, `notes`, `brain`).
   - **Preferred language:** Which language should be used for writing and maintaining this vault (notes, `META.md`, logs, `STATE.md`, `SUMMARY.md`)? Default is English (`en`), or any language the user prefers. Switch to that language for the rest of onboarding.
   - **Domains (Level 1):** Propose the four defaults — `life/`, `work/`, `learning/`, `tech/` — and invite the user to keep, rename, remove, or add domains. Default ops location is `tech/ops/` (or `<first-domain>/ops/` if `tech/` is removed).
   - **Git & remote backup:**
     - If `git` is installed and no repo exists yet: ask whether to run `git init` and optionally connect an online remote (GitHub, GitLab, Gitea, etc.) to keep the history backed up across machines. If they prefer local-only, proceed with local commits and clearly warn that **without an online remote, losing the machine or disk also loses the history**.
     - If a Git repo exists **with** a remote: confirm you should keep it synced (`pull`/`commit`/`push`).
     - If `git` is **not** installed: proceed safely, warn that there is no versioning/backup, and note that logs older than 14 days will be **moved to `archive/` instead of deleted**.
   - **Agent name slug** (only if `AGENT_NAME` env var is unset and runtime identity is unclear): Ask what lowercase `kebab-case` name to use for daily logs (e.g., `claude`, `codex`, `assistant`, `laptop-agent`).
3. **Run the initializer script** bundled with this skill (`<skill_dir>/scripts/init-memtree.sh`):
   ```bash
   bash "<skill_dir>/scripts/init-memtree.sh" \
     --target "." \
     --title "<vault-title>" \
     --language "<lang>" \
     --domains "life,work,learning,tech" \
     --ops-domain "tech" \
     --agent "<agent-slug>"
   ```
   Add `--git-init` if the user agreed to initialize a local Git repository (and add `--dry-run` first if they want to preview the tree). The script automatically creates `AGENTS.md` plus thin cross-harness pointers (`CLAUDE.md`, `GEMINI.md`, `.github/copilot-instructions.md`).
4. **Orient the user & start working:**
   Show the generated directory tree in ~8 lines, mention the generated scripts (`./indexer.sh`, `./check-links.sh`, `./graph.sh`), repeat the Git backup status in one line, and ask: *"What topic or project would you like to add first?"*

---

## 3. Mode B — Existing Non-Empty Directory (Safe Scan & Proposal)

**NEVER move, rename, or delete existing files without explicit user approval.**

1. Ask whether the user wants a **read-only scan** to propose a `memtree.md` layout for the folder, confirm their **vault title** (default: folder name) and **preferred vault language**, and report the Git/remote status.
2. Once approved, read `references/migration-guide.md` and run a read-only inspection (top-level entries, depth, file counts, existing `AGENTS.md`/`CLAUDE.md`/`GEMINI.md`/`README.md`, and system exceptions like `.github/`, `backlog/`, `node_modules/`).
3. Present a concise proposal:
   - Preferred language and Git sync plan (existing remote, local-only with warning, or no Git).
   - Proposed **Level 1 Domains** and **Level 2 Topics** (lowercase `kebab-case`).
   - Exact **mapping table** (`old path -> new path`).
   - **Excluded system directories** (kept untouched at root and added to `exclude_dirs` in `.memtree.conf`).
   - Any ambiguous files needing the user's call.
4. **Wait for explicit approval.** Only after approval:
   - Move files (`git mv` when inside a Git repository).
   - Run `init-memtree.sh --adopt` to add scripts/config/missing pointer files without overwriting existing user files.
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
- **Level-3 entry points:** Always give each Level-3 `Item` a concise `README.md` summarizing purpose, status, and key links (`index.html` renders it inline when opening the folder). If an item grows deep or complex, add a local `INDEX.md` inside it to map its subfolders.
- **Lowercase `kebab-case`** for all folders at Levels 1–3.
- **Vault language:** Follow `language` in `.memtree.conf` / `golden-rules.md` consistently across notes, `META.md`, logs, `STATE.md`, and `SUMMARY.md`.
- **New Level 1–3 directory?** Create its `META.md` immediately and run `./indexer.sh`.
- **Moved or renamed Markdown files?** Run `./check-links.sh` and fix reported broken links.
- **Per-agent daily logs:** Write to `<ops_dir>/memory/logs/YYYY-MM-DD-<agent>.md` so concurrent agents never overwrite each other.
- **Shared `STATE.md`:** Update in place; when using Git with a remote, always `pull --rebase --autostash` before editing and push after.
- **Safe 14-day compaction:** When `./indexer.sh` flags logs older than `compaction_days` (default `14`), summarize each file into 1–2 concise bullets in `<ops_dir>/memory/SUMMARY.md`.
  - **If inside a Git repository:** delete the compacted log from `logs/` (Git preserves full history).
  - **If NOT inside a Git repository:** **never delete it**—move it to `<ops_dir>/memory/archive/` instead so history is preserved.
  - When `SUMMARY.md` exceeds ~60 lines, move its oldest tail into `<ops_dir>/memory/archive/`.
- **Single source of truth:** Keep vault rules in `AGENTS.md`; `CLAUDE.md`, `GEMINI.md`, and `.github/copilot-instructions.md` stay thin pointers to `AGENTS.md`.
- **Zero secrets:** Never write tokens, passwords, API keys, or private keys into vault files or logs.
- **Optional external tools:** `memtree.md` stays tool-agnostic. If the user runs a separate task tracker or site folder at root, declare it in `.memtree.conf` (`exclude_dirs=...`) so the indexer ignores it cleanly.

### Memory Update Trigger
When the user says **"update memory"** (or the equivalent phrase in their preferred language):
1. Pull latest changes if in a Git repo with a remote (`git pull --rebase --autostash`).
2. Update `<ops_dir>/memory/STATE.md` if current facts/status changed.
3. Append a concise signed entry to `<ops_dir>/memory/logs/YYYY-MM-DD-<agent>.md`.
4. Add/update durable notes inside the relevant `<domain>/<topic>/<item>/` folder.
5. Run `./indexer.sh` (and `./check-links.sh` if links/files moved); confirm `0` errors.
6. If inside a Git repo: commit in English (or the vault's chosen language if configured) and push when a remote exists, leaving a clean working tree.

---

## 5. Bundled Files

- **Scripts:**
  - `scripts/init-memtree.sh` — Initializes a fresh vault or adopts an existing folder, creates cross-harness pointer files, and checks Git/remote status.
  - `scripts/indexer.sh` — Pure-Bash 3-level indexer (`index.md`, `index.html`, `.index-timestamp`, `indexer-errors.log`).
  - `scripts/check-links.sh` — Pure-Bash relative Markdown link validator (`link-errors.log`).
  - `scripts/graph.sh` — Lightweight interactive knowledge graph (`graph.html`).
- **References (load on demand):**
  - `references/architecture.md` — Hierarchy specification, `META.md` format, `.memtree.conf`, and safe compaction lifecycle.
  - `references/migration-guide.md` — Step-by-step safe migration workflow for existing non-empty folders.
  - `references/multi-agent-sync.md` — Multi-agent naming, Git sync, local-only warnings, and conflict resolution.
