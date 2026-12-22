# memtree.md

**A simple, durable, 3-level Markdown memory structure for humans and AI agents.**

Inspired by the clarity of Johnny Decimal—without the 10-slot numeric ceiling—`memtree.md` gives any folder a predictable layout that both people and AI coding agents can navigate with plain files, Git, and zero databases.

```text
<vault>/
├── .memtree.conf            # Optional tiny config (domains, ops dir, exclusions)
├── AGENTS.md                # Mandatory boot order and operating rules
├── index.md / index.html    # Generated deterministically by ./indexer.sh
├── graph.html               # Generated optionally by ./graph.sh
├── life/                    # Level 1 — Domain   (META.md only)
│   └── home/                # Level 2 — Topic    (META.md only)
│       └── maintenance/     # Level 3 — Item     (free internal structure)
├── work/
│   └── clients/
│       └── acme-corp/
├── learning/
│   └── reading/
│       └── distributed-systems/
└── tech/
    ├── ops/
    │   ├── rules/
    │   │   └── golden-rules.md
    │   └── memory/
    │       ├── STATE.md     # Shared live snapshot (updated in place)
    │       ├── SUMMARY.md   # Compacted history (logs older than 14 days)
    │       ├── logs/        # Per-agent daily logs: YYYY-MM-DD-<agent>.md
    │       └── archive/     # Overflow tail from SUMMARY.md
    └── projects/
        └── my-app/
```

---

## Why `memtree.md`?

- **One pattern, zero lock-in.** Plain Markdown + Git. Works with Claude Code, Codex, OpenCode, Cursor, Gemini CLI, Antigravity, Obsidian, VS Code, or `grep`.
- **No `inbox/` or `archive/` dumping grounds at root.** Every piece of knowledge lands directly in `<domain>/<topic>/<item>/` and stays findable forever.
- **Metadata only at Levels 1–2.** Humans and agents scan `index.md` instead of drowning in hundreds of files on startup. Inside Level 3 (`Item`), organize freely.
- **Conflict-free multi-agent memory.** Each agent writes its own daily log (`YYYY-MM-DD-<agent>.md`). `STATE.md` stays a single shared snapshot.
- **Pure-Bash tooling, zero runtime dependencies.** `indexer.sh`, `check-links.sh`, and `graph.sh` require no LLM, no database, and no package manager.
- **Self-cleaning over time.** A built-in 14-day reminder prompts agents to compact old daily logs into 1–2 summary lines inside `SUMMARY.md` while Git keeps the full history.

---

## Quick Start

### 1. Install the Skill (one command)

Using the open [Agent Skills](https://agentskills.io) CLI:

```bash
npx skills add tazzo/memtree.md
```

**Manual installation** (for any harness without `npx skills`):

```bash
git clone https://github.com/tazzo/memtree.md.git ~/.local/share/memtree.md
ln -s ~/.local/share/memtree.md ~/.claude/skills/memtree   # Claude Code
# or ~/.agents/skills/memtree, ~/.codex/skills/memtree, ~/.gemini/skills/memtree
```

### 2. Initialize a Vault

Open your AI agent inside any folder and simply say:

> **`init`** (or *"initialize this folder with memtree"*)

- **If the folder is empty:** the agent explains the structure in a few lines, asks your **preferred vault language**, proposes the four default domains (`life/`, `work/`, `learning/`, `tech/`) for you to customize, creates the skeleton + scripts, and asks what you want to start with.
- **If the folder already has files:** the agent **never moves anything automatically**. It asks whether you want a read-only scan and proposes a `old path -> new path` reorganization table for your approval first.

**Or run the initializer directly from your terminal:**

```bash
bash ~/.agents/skills/memtree/scripts/init-memtree.sh --target ./my-vault
```

Common options:

```bash
# Custom language, domains (ops defaults to tech/ops, or first domain if tech is absent)
bash scripts/init-memtree.sh --target ./my-vault --language it --domains "personal,work,projects" --ops-domain personal --agent laptop-claude

# Preview without writing any files
bash scripts/init-memtree.sh --target ./my-vault --dry-run

# Add memtree scripts/config to an already-organized folder without overwriting content
bash scripts/init-memtree.sh --target ./existing-vault --adopt --exclude "backlog,attachments"
```

---

## Daily Scripts (Included in Every Vault)

| Script | Purpose | Output |
| --- | --- | --- |
| `./indexer.sh` | Scans Levels 1–3, checks `META.md`, flags stray files at Levels 1–2, reads optional `status:`, flags logs > 14 days | `index.md`, `index.html`, `.index-timestamp`, `indexer-errors.log` |
| `./check-links.sh` | Validates relative Markdown links across active files and suggests moved-file candidates | `link-errors.log` (exit `1` on errors) |
| `./graph.sh` | Generates a self-contained interactive knowledge graph from active Markdown links | `graph.html` |

---

## Core Conventions

1. **Strict 3-level top hierarchy:** `<domain>/<topic>/<item>/`, all lowercase `kebab-case`.
2. **Metadata-only Levels 1–2:** Only `META.md` (and optional `index.md`/`INDEX.md`) allowed in `Domain/` and `Domain/Topic/`.
3. **Free structure from Level 3 onward:** Create whatever subfolders, assets, or local indexes an `Item` needs—no `META.md` required below Level 3.
4. **Boot order for agents:** `golden-rules.md` → `STATE.md` → recent `logs/` (2–3 days) → `index.md` (`SUMMARY.md` and `archive/` only on demand).
5. **14-day compaction:** Logs older than 14 days compress to 1–2 bullets in `SUMMARY.md`, then leave `logs/` (Git keeps history). Past ~60 lines, `SUMMARY.md` moves its oldest tail into `archive/`.
6. **Optional root tools stay outside:** Need a separate task tracker (like `backlog/`), CI config (`.github/`), or app folder? List it in `.memtree.conf` under `exclude_dirs`.

---

## Repository Layout

```text
memtree.md/
├── SKILL.md                    # Agent Skills entry point (read by AI harnesses)
├── scripts/
│   ├── init-memtree.sh         # Vault initializer & non-destructive adopter
│   ├── indexer.sh              # Pure-Bash 3-level indexer
│   ├── check-links.sh          # Pure-Bash relative link checker
│   └── graph.sh                # Pure-Bash HTML knowledge graph generator
├── templates/                  # Starter files rendered during initialization
└── references/
    ├── architecture.md         # Full 3-level spec, META.md, .memtree.conf
    ├── migration-guide.md      # Safe scan-and-propose guide for existing folders
    └── multi-agent-sync.md     # Per-agent logs, Git sync, conflict rules
```

---

## Roadmap

- Dedicated documentation website for `memtree.md` inspired by the simplicity and clarity of Johnny Decimal (interactive tree explorer, copy-paste setup, migration examples).
- Optional example starter packs (personal PKM, solo developer, small multi-agent team).
- Automated CI tests for Bash 4/5 and macOS compatibility.

---

## License

[MIT](LICENSE) — created by [tazzo](https://github.com/tazzo).
