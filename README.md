# memtree.md

**Just a folder. Plain Markdown, Git, and pure Bash—and it works.**

[Documentation & interactive preview → **memtree.tazlab.net**](https://memtree.tazlab.net)

`memtree.md` is an open Agent Skill and directory standard that turns any folder into a clean, durable memory vault for humans and AI agents. Inspired by the clarity of [Johnny.Decimal](https://johnnydecimal.com/) (by **Johnny Noble**)—without numeric limits—it gives every note a predictable place, keeps agent startup context lean, and ships with a polished offline browser explorer and Markdown reader.

**Zero runtime dependencies.** No Python, no Node.js, no database, no vector store, no background server, no build step. Just files in a folder and standard Bash scripts.

---

## Core Design

### 1. Three Predictable Levels, Free Inside
Every vault organizes knowledge into three fixed lowercase `kebab-case` levels:

```text
<vault>/
├── .memtree.conf                 # Plain key=value config (title, language, exclusions, depth caps)
├── AGENTS.md                     # Single source of truth for agent boot order and rules
├── CLAUDE.md                     # Thin pointer (@AGENTS.md) for Claude Code
├── GEMINI.md                     # Thin pointer to AGENTS.md for Gemini CLI / Antigravity
├── .github/
│   └── copilot-instructions.md   # Thin pointer to AGENTS.md for GitHub Copilot / VS Code
├── index.md                      # Compact Level 1–3 map for AI agents
├── index.html                    # Interactive lazy full-depth explorer + Markdown viewer
├── memtree-docs.js               # Offline Markdown bundle for instant file:// reading
├── life/                         # Level 1 — Domain   (META.md only)
│   └── home/                     # Level 2 — Topic    (META.md only)
│       └── maintenance/          # Level 3 — Item     (free internal structure)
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
    │       ├── STATE.md          # Shared current-state snapshot (updated in place)
    │       ├── SUMMARY.md        # Rolling compacted summary (logs older than 14 days)
    │       ├── logs/             # Per-agent daily logs: YYYY-MM-DD-<agent>.md
    │       └── archive/          # Overflow tail from SUMMARY.md (and safe store without Git)
    └── projects/
        └── my-app/
```

- **Levels 1–2 (`Domain / Topic`)** hold only `META.md` (and optional `index.md`/`INDEX.md`). Agents scan `index.md` in one read instead of drowning in hundreds of files.
- **Level 3 (`Item`) and deeper** hold all real content, assets, and subfolders—organized however works best for the topic. Give each item a concise `README.md` (displayed inline in `index.html`), and add a local `INDEX.md` whenever an item grows deep or complex.
- **Direct placement.** Every new note goes straight into its `<domain>/<topic>/<item>/` home, so `grep`, `rg`, editors, and agents always know where to look.
- **Optional status metadata.** Any Level-3 `META.md` can declare `status: active`, `paused`, `archived`, or `reference` in YAML frontmatter.

### 2. Conflict-Free Multi-Agent Memory
When multiple agents or machines share one vault:

- **`STATE.md`** stays a single concise snapshot of current facts and priorities.
- **Per-agent daily logs** (`YYYY-MM-DD-<agent>.md`) let concurrent agents write on the same day without merge conflicts.
- **Clear boot order:** `golden-rules.md` → `STATE.md` → last 2–3 days of `logs/` → `index.md` (`SUMMARY.md` and `archive/` only on demand).
- **14-day compaction:** `./indexer.sh` flags daily logs older than `compaction_days` so they compress into 1–2 bullets inside `SUMMARY.md`. Inside Git, compacted logs leave `logs/` while Git keeps full history; without Git, they move safely into `archive/`.
- **Git safety built into `init`:** Detects existing repos and remotes, offers `--git-init` for local-only versioning (with a clear backup reminder when no remote is attached), and gracefully protects old logs when Git is absent.

### 3. Built-In Offline Explorer & Markdown Viewer
Run `./indexer.sh` and double-click `index.html`—no local server required:

- **Lazy full-depth tree:** Starts clean with Domains open and Topics collapsed. JavaScript renders deeper subfolders on demand as you expand or search (configurable up to `explorer_max_depth=6`).
- **Integrated Markdown reader:** Opening a Level-3+ folder shows its files plus its `README.md` rendered inline (GitHub-style), followed by **Links to & Backlinks** (computed offline from `memtree-docs.js`). Click any `.md` file for full view—frontmatter chips, headings, tables, checklists, callouts, code blocks with *Copy*, clearly highlighted links (including inline-code links and `↗` markers for external URLs), and internal `.md` links that stay inside the viewer.
- **Offline-first (`file://` ready):** Notes are bundled in `memtree-docs.js` with per-file (`embed_max_kb=150`) and total (`embed_total_max_mb=4`) size caps so large vaults stay snappy. When served over HTTP, `fetch()` handles any extra files dynamically.
- **Media & file browsing:** Images preview inline; PDFs, HTML, scripts, and other assets show extension badges and open directly.
- **Instant search & warm themes:** Press `/` to filter folders, descriptions, and filenames; filter by status or anomalies; toggle between warm paper-style **☀ Light** and **☾ Dark** mode (saved locally in `localStorage`).

---

## Quick Start

### 1. Install the Skill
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

### 2. Initialize a Folder

#### Option A — With an AI agent (recommended)
1. **Create or enter your target folder** (e.g., `mkdir my-vault && cd my-vault`).
2. **Start your AI agent inside that folder** (`claude`, `codex`, `gemini`, `opencode`, or open the folder in Cursor / VS Code / Antigravity).
3. **Send this message in the agent's chat** *(not a shell command)*:

   > **`Use memtree to initialize this folder.`** *(shorter phrases like `"init"` or `"set up memtree here"` also work once the skill is loaded; any language is fine)*

- **Empty directory:** The agent briefly explains the layout, asks for your **vault title**, **preferred language**, **Level-1 domains** (defaulting to `life/`, `work/`, `learning/`, `tech/`), **Git / remote backup preference**, and **agent slug** (if unknown), then creates the vault and runs the initial checks.
- **Existing non-empty directory:** Nothing is moved automatically. Ask *"Scan this folder with memtree and propose a layout before moving anything."* and the agent will present an `old path → new path` mapping for your approval first.

#### Option B — Without an AI agent (terminal only)

```bash
# Installed via: npx skills add tazzo/memtree.md
bash ~/.agents/skills/memtree/scripts/init-memtree.sh --target ./my-vault

# Installed manually via: git clone ... ~/.local/share/memtree.md
bash ~/.local/share/memtree.md/scripts/init-memtree.sh --target ./my-vault
```

Common options:

```bash
# Custom title, language, domains, and local Git repository
bash scripts/init-memtree.sh \
  --target ./my-vault \
  --title "My Vault" \
  --language it \
  --domains "personal,work,projects" \
  --ops-domain personal \
  --agent laptop-claude \
  --git-init

# Preview without writing any files
bash scripts/init-memtree.sh --target ./my-vault --dry-run

# Add memtree scripts/config/pointers to an existing folder without overwriting content
bash scripts/init-memtree.sh --target ./existing-vault --adopt --exclude "tasks,site"
```

---

## Configuration (`.memtree.conf` & `AGENT_NAME`)

Every vault keeps its settings in a plain `key=value` file at root called `.memtree.conf` (parsed safely without executing shell code). Edit it anytime and re-run `./indexer.sh`:

```ini
# Vault identity & defaults
vault_title=my-vault
language=en
ops_dir=tech/ops
compaction_days=14

# Offline explorer & Markdown bundle limits
explorer_max_depth=6
embed_max_kb=150
embed_total_max_mb=4

# Special directory rules (comma-separated relative paths)
exclude_dirs=.git,.github,.worktrees
browse_dirs=backlog
allow_files_dirs=
ignore_missing_meta_dirs=
```

| Key | Default | Purpose |
| --- | --- | --- |
| `vault_title` | Folder name | Title shown in `AGENTS.md`, `STATE.md`, `index.md`, and `index.html` |
| `language` | `en` | Preferred language for vault notes, `META.md`, logs, `STATE.md`, and `SUMMARY.md` |
| `ops_dir` | `tech/ops` | Relative path hosting `rules/` and `memory/` |
| `compaction_days` | `14` | Age threshold (days) for daily log compaction reminders |
| `explorer_max_depth` | `6` | Maximum folder depth included in the lazy `index.html` explorer (`index.md` & `META.md` checks always stay at Levels 1–3) |
| `embed_max_kb` | `150` | Max size per Markdown note bundled into `memtree-docs.js` for offline `file://` viewing |
| `embed_total_max_mb` | `4` | Total size cap for `memtree-docs.js` (priority goes to active docs and Levels 1–3) |
| `exclude_dirs` | `.git,.github,.worktrees` | Root directories completely hidden from `index.md`, `index.html`, and all checks |
| `browse_dirs` | *(empty)* | Externally managed root directories (e.g. `backlog`, `site`) shown and readable in `index.html` (empty subdirectories are skipped to match Git clones), but exempt from `index.md` and lint errors |
| `allow_files_dirs` | *(empty)* | Governed paths (exact path or subtree) allowed to hold content files at Levels 1–2 without `CONTENT_AT_LEVEL_*` errors |
| `ignore_missing_meta_dirs` | *(empty)* | Governed paths (exact path or subtree) exempt from `MISSING_META` / `EMPTY_META` errors |

**Agent identity (`AGENT_NAME`):** set `export AGENT_NAME="laptop-claude"` (lowercase `kebab-case`) in your shell or agent environment so each agent automatically writes to its own `YYYY-MM-DD-<agent>.md` daily log without asking.

See [`references/architecture.md`](references/architecture.md) for the full specification.

---

## Bundled Scripts (Pure Bash, Zero External Dependencies)

All maintenance scripts live right inside every initialized vault and rely only on Bash plus standard POSIX tools (`find`, `awk`, `sort`, `sed`, `date`):

| Script | What it does | Output |
| --- | --- | --- |
| `./indexer.sh` | Checks `META.md` & Levels 1–2 cleanliness, flags logs older than `compaction_days`, updates the compact agent map, and builds the lazy full-depth explorer + offline Markdown bundle | `index.md`, `index.html`, `memtree-docs.js`, `.index-timestamp`, `indexer-errors.log` |
| `./check-links.sh` | Validates relative Markdown links across active files and suggests moved-file candidates | `link-errors.log` (exit `1` on errors) |

---

## Works With Every Major Agent Harness

`memtree.md` follows both the open [Agent Skills](https://agentskills.io) layout (`SKILL.md` at repository root) and the [`AGENTS.md`](https://agents.md) single-source-of-truth convention:

| File | Read by |
| --- | --- |
| `AGENTS.md` | Codex, Cursor, OpenCode, Windsurf, and any `agents.md`-compatible agent |
| `CLAUDE.md` (`@AGENTS.md`) | Claude Code (native import) |
| `GEMINI.md` | Gemini CLI and Antigravity |
| `.github/copilot-instructions.md` | GitHub Copilot / VS Code |

Rules live in **one** place (`AGENTS.md`); the other three files stay thin pointers so instructions never drift.

---

## Repository Layout

```text
memtree.md/
├── AGENTS.md                   # Contributor/agent rules for this repo
├── CLAUDE.md                   # Thin pointer (@AGENTS.md)
├── GEMINI.md                   # Thin pointer to AGENTS.md
├── .github/
│   └── copilot-instructions.md # Thin pointer to AGENTS.md
├── SKILL.md                    # Agent Skills entry point
├── scripts/
│   ├── init-memtree.sh         # Vault initializer & non-destructive adopter
│   ├── indexer.sh              # Pure-Bash indexer, lazy explorer, Markdown viewer & backlinks
│   └── check-links.sh          # Pure-Bash relative link checker
├── templates/                  # Starter templates rendered during initialization
└── references/
    ├── architecture.md         # Hierarchy spec, META.md format, .memtree.conf
    ├── migration-guide.md      # Safe scan-and-propose guide for existing folders
    └── multi-agent-sync.md     # Git modes, per-agent logs, conflict rules
```

---

## Roadmap

- Optional starter templates for common workflows (personal PKM, solo developer, multi-agent team).
- Automated CI matrix covering Bash 4/5 and macOS BSD utilities.

Documentation website is live at [memtree.tazlab.net](https://memtree.tazlab.net) ([source](https://github.com/tazzo/memtree.tazlab.net)).

---

## Credits & License

Warmly inspired by [Johnny.Decimal](https://johnnydecimal.com/), created by **Johnny Noble**.

[MIT](LICENSE) — created by [tazzo](https://github.com/tazzo).
