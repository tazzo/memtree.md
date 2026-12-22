# memtree.md — Contributor & Agent Instructions

This repository publishes the **memtree.md** Agent Skill (`SKILL.md`, pure-Bash scripts, starter templates, and reference guides).

## Repository Conventions
- **English everywhere:** Every file, script, template, comment, doc, and commit message in this repository must be in English. (Individual user vaults created by `init-memtree.sh` ask for and store their own `language=` setting.)
- **Single-skill layout (open standard):** Keep `SKILL.md` at the repository root with `name: memtree` so `npx skills add tazzo/memtree.md` and manual symlink installs work out of the box.
- **Zero runtime dependencies:** Scripts under `scripts/` must stay pure Bash + standard POSIX utilities (`find`, `awk`, `sort`, `sed`, `date`). Aim for Linux and macOS compatibility (`date -Is || date ...`, no associative arrays in `check-links.sh`).
- **Safe by default:** `init-memtree.sh` must refuse to run silently on non-empty directories without `--adopt`, never overwrite existing user files in `--adopt` mode, and never execute `.memtree.conf` as shell code.
- **No lock-in:** Do not embed org-specific tools, secret managers, or third-party tracker names into defaults. Keep `memtree.md` useful for any human or AI agent.

## Verification Checklist Before Pushing
1. Run `bash -n scripts/*.sh`.
2. Test `scripts/init-memtree.sh` in a temporary directory for:
   - Empty directory with defaults and custom `--language` / `--domains` / `--ops-domain`.
   - Non-empty directory refusal (without `--adopt`) and preservation (with `--adopt`).
   - `indexer.sh`, `check-links.sh`, and `graph.sh` output (0 errors on fresh vaults, catches broken links and stray Level 1–2 files).
3. Keep `CLAUDE.md`, `GEMINI.md`, and `.github/copilot-instructions.md` as thin pointers to `AGENTS.md`—never duplicate rules across them.
