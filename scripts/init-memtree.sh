#!/usr/bin/env bash
# Initialize a new memtree.md vault or adopt an existing directory non-destructively.
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_SRC="${SKILL_DIR}/scripts"
TEMPLATES_SRC="${SKILL_DIR}/templates"

TARGET_DIR="."
DOMAINS_RAW="life,work,learning,tech"
OPS_DOMAIN=""
EXCLUDE_RAW=".git,.github,.worktrees"
AGENT_SLUG="${AGENT_NAME:-agent}"
VAULT_LANG="en"
COMPACTION_DAYS="14"
VAULT_TITLE=""
ADOPT=0
DRY_RUN=0
GIT_INIT=0

usage() {
  cat <<'EOF'
Usage: init-memtree.sh [OPTIONS]

Initialize a fresh 3-level memtree.md vault or adopt an existing directory
without overwriting user content.

Options:
  --target DIR            Target directory (default: .)
  --domains LIST          Comma-separated Level 1 domains in kebab-case
                          (default: life,work,learning,tech)
  --ops-domain NAME       Domain that hosts <domain>/ops/ (default: tech if
                          present, otherwise the first domain)
  --title TEXT            Vault title for generated index/graph
                          (default: target folder basename)
  --agent SLUG            Agent slug for initial daily log (default: $AGENT_NAME or "agent")
  --language LANG         Preferred vault language saved to .memtree.conf (default: en)
  --exclude LIST          Additional comma-separated root dirs excluded from indexing
  --compaction-days N     Days before daily logs trigger compaction reminder (default: 14)
  --adopt                 Non-destructive mode: add missing scripts/config/META templates
                          without overwriting existing AGENTS.md, STATE.md, or user files
  --git-init              Initialize a local Git repository if git is installed and no repo exists yet
  --dry-run               Print planned actions without writing files
  -h, --help              Show this help message
EOF
}

validate_slug() {
  local val="$1"
  local label="$2"
  if [[ ! "$val" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    printf 'Error: %s must be lowercase kebab-case (got: %s)\n' "$label" "$val" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      TARGET_DIR="$2"; shift 2 ;;
    --domains)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      DOMAINS_RAW="$2"; shift 2 ;;
    --ops-domain)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      OPS_DOMAIN="$2"; shift 2 ;;
    --title)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      VAULT_TITLE="$2"; shift 2 ;;
    --agent)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      AGENT_SLUG="$2"; shift 2 ;;
    --language)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      VAULT_LANG="$2"; shift 2 ;;
    --exclude)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      EXCLUDE_RAW="${EXCLUDE_RAW},${2}"; shift 2 ;;
    --compaction-days)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      COMPACTION_DAYS="$2"; shift 2 ;;
    --adopt)
      ADOPT=1; shift ;;
    --git-init)
      GIT_INIT=1; shift ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      printf 'Unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2 ;;
  esac
done

mkdir -p "$TARGET_DIR"
TARGET_DIR="$(cd "$TARGET_DIR" && pwd)"
[[ -z "$VAULT_TITLE" ]] && VAULT_TITLE="$(basename "$TARGET_DIR")"

if [[ ! "$COMPACTION_DAYS" =~ ^[0-9]+$ || "$COMPACTION_DAYS" -lt 1 ]]; then
  printf 'Error: --compaction-days must be a positive integer (got: %s)\n' "$COMPACTION_DAYS" >&2
  exit 2
fi

# Sanitize agent slug and language value gracefully
AGENT_SLUG="$(printf '%s' "$AGENT_SLUG" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9-' '-')"
AGENT_SLUG="${AGENT_SLUG#-}"
AGENT_SLUG="${AGENT_SLUG%-}"
[[ -z "$AGENT_SLUG" ]] && AGENT_SLUG="agent"
VAULT_LANG="$(printf '%s' "$VAULT_LANG" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
[[ -z "$VAULT_LANG" ]] && VAULT_LANG="en"

# Parse & validate domains
IFS=',' read -r -a RAW_DOMAINS <<< "$DOMAINS_RAW"
DOMAINS=()
for d in "${RAW_DOMAINS[@]}"; do
  d="${d#"${d%%[![:space:]]*}"}"
  d="${d%"${d##*[![:space:]]}"}"
  [[ -z "$d" ]] && continue
  validate_slug "$d" "domain"
  DOMAINS+=("$d")
done

if [[ "${#DOMAINS[@]}" -eq 0 ]]; then
  printf 'Error: at least one domain is required.\n' >&2
  exit 2
fi

# Determine ops domain
if [[ -z "$OPS_DOMAIN" ]]; then
  OPS_DOMAIN="${DOMAINS[0]}"
  for d in "${DOMAINS[@]}"; do
    if [[ "$d" == "tech" ]]; then
      OPS_DOMAIN="tech"
      break
    fi
  done
else
  validate_slug "$OPS_DOMAIN" "ops-domain"
fi

OPS_DIR="${OPS_DOMAIN}/ops"

# Deduplicate exclude list
IFS=',' read -r -a RAW_EXCLUDES <<< "$EXCLUDE_RAW"
EXCLUDES_LIST=()
for ex in "${RAW_EXCLUDES[@]}"; do
  ex="${ex#"${ex%%[![:space:]]*}"}"
  ex="${ex%"${ex##*[![:space:]]}"}"
  ex="${ex#/}"; ex="${ex%/}"
  [[ -z "$ex" ]] && continue
  seen=0
  for cur in "${EXCLUDES_LIST[@]:-}"; do
    [[ "$cur" == "$ex" ]] && seen=1
  done
  [[ "$seen" -eq 0 ]] && EXCLUDES_LIST+=("$ex")
done
EXCLUDES_CSV="$(IFS=','; printf '%s' "${EXCLUDES_LIST[*]}")"

# Safety check when not in --adopt mode: refuse to run silently on non-empty dirs
if [[ "$ADOPT" -eq 0 ]]; then
  non_empty="$(find "$TARGET_DIR" -mindepth 1 -maxdepth 1 \
    ! -name '.git' ! -name '.agents' ! -name '.claude' ! -name '.codex' \
    ! -name '.cursor' ! -name '.gemini' ! -name '.github' ! -name '.gitignore' \
    ! -name '.DS_Store' -print -quit)"
  if [[ -n "$non_empty" ]]; then
    printf 'Error: target directory is not empty (%s).\n' "$(basename "$non_empty")" >&2
    printf 'Use --adopt to add memtree scripts/config without overwriting existing files, or run a read-only scan proposal first.\n' >&2
    exit 1
  fi
fi

INIT_DATE="$(date +%Y-%m-%d)"

default_domain_desc() {
  case "$1" in
    life) printf 'Personal life, household, health, finances, travel, and non-technical notes.' ;;
    work) printf 'Career, job search, clients, contracts, and professional projects.' ;;
    learning) printf 'Courses, books, study notes, research, and reference material.' ;;
    tech) printf 'Software, infrastructure, configurations, scripts, operations, and technical projects.' ;;
    *) printf 'Top-level %s domain (customize this description).' "$1" ;;
  esac
}

title_case() {
  local s="$1"
  s="${s//-/ }"
  awk '{ for(i=1;i<=NF;i++) $i=toupper(substr($i,1,1)) tolower(substr($i,2)); print }' <<< "$s"
}

DOMAIN_LIST_MD=""
DOMAINS_INLINE=""
for d in "${DOMAINS[@]}"; do
  desc="$(default_domain_desc "$d")"
  DOMAIN_LIST_MD="${DOMAIN_LIST_MD}- **\`${d}/\`** — ${desc}"$'\n'
  if [[ -n "$DOMAINS_INLINE" ]]; then
    DOMAINS_INLINE="${DOMAINS_INLINE}, \`${d}/\`"
  else
    DOMAINS_INLINE="\`${d}/\`"
  fi
done
DOMAIN_LIST_MD="${DOMAIN_LIST_MD%$'\n'}"

# Safe template substitution using Python-free awk/bash literal replacements
render_template() {
  local src="$1"
  local content
  content="$(cat "$src")"
  content="${content//\{\{VAULT_TITLE\}\}/$VAULT_TITLE}"
  content="${content//\{\{OPS_DIR\}\}/$OPS_DIR}"
  content="${content//\{\{COMPACTION_DAYS\}\}/$COMPACTION_DAYS}"
  content="${content//\{\{INIT_DATE\}\}/$INIT_DATE}"
  content="${content//\{\{AGENT_NAME\}\}/$AGENT_SLUG}"
  content="${content//\{\{LANGUAGE\}\}/$VAULT_LANG}"
  content="${content//\{\{DOMAINS_INLINE\}\}/$DOMAINS_INLINE}"
  content="${content//\{\{DOMAIN_LIST\}\}/$DOMAIN_LIST_MD}"
  printf '%s\n' "$content"
}

write_file_safe() {
  local dest="$1"
  local content="$2"
  local rel="${dest#"$TARGET_DIR"/}"
  if [[ -e "$dest" && "$ADOPT" -eq 1 ]]; then
    printf '  [skip]   %s (already exists)\n' "$rel"
    return 0
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '  [create] %s\n' "$rel"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  printf '%s' "$content" > "$dest"
  printf '  [create] %s\n' "$rel"
}

copy_script() {
  local name="$1"
  local dest="${TARGET_DIR}/${name}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    printf '  [copy]   %s\n' "$name"
    return 0
  fi
  cp "${SCRIPTS_SRC}/${name}" "$dest"
  chmod +x "$dest"
  printf '  [copy]   %s\n' "$name"
}

printf 'Initializing memtree.md in %s\n' "$TARGET_DIR"
printf '  Language: %s | Domains: %s | Ops: %s/ | Agent: %s | Adopt: %d | Dry-run: %d\n' \
  "$VAULT_LANG" "$DOMAINS_INLINE" "$OPS_DIR" "$AGENT_SLUG" "$ADOPT" "$DRY_RUN"

# 1. Domain folders + META.md
for d in "${DOMAINS[@]}"; do
  title="$(title_case "$d")"
  desc="$(default_domain_desc "$d")"
  write_file_safe "${TARGET_DIR}/${d}/META.md" "# ${title}"$'\n'"${desc}"$'\n'
done

# 2. Ops hierarchy (rules + memory)
ops_parent_title="$(title_case "$OPS_DOMAIN")"
if [[ ! -e "${TARGET_DIR}/${OPS_DOMAIN}/META.md" ]]; then
  write_file_safe "${TARGET_DIR}/${OPS_DOMAIN}/META.md" "# ${ops_parent_title}"$'\n'"$(default_domain_desc "$OPS_DOMAIN")"$'\n'
fi
write_file_safe "${TARGET_DIR}/${OPS_DIR}/META.md" $'# Ops\nOperational governance and continuity: rules and shared multi-agent memory.\n'
write_file_safe "${TARGET_DIR}/${OPS_DIR}/rules/META.md" $'# Rules\nMandatory policies, standards, and operating conventions for this vault.\n'
write_file_safe "${TARGET_DIR}/${OPS_DIR}/memory/META.md" $'# Memory\nCurrent state snapshot, compacted history, short-term per-agent daily logs, and archive.\n'

if [[ "$DRY_RUN" -eq 0 ]]; then
  mkdir -p "${TARGET_DIR}/${OPS_DIR}/memory/logs" "${TARGET_DIR}/${OPS_DIR}/memory/archive"
fi

# 3. Core templates
write_file_safe "${TARGET_DIR}/.memtree.conf" "# memtree.md configuration (plain key=value; never executed as shell code)"$'\n'"vault_title=${VAULT_TITLE}"$'\n'"language=${VAULT_LANG}"$'\n'"ops_dir=${OPS_DIR}"$'\n'"exclude_dirs=${EXCLUDES_CSV}"$'\n'"compaction_days=${COMPACTION_DAYS}"$'\n'
write_file_safe "${TARGET_DIR}/.gitignore" "$(cat "${TEMPLATES_SRC}/gitignore.tmpl")"$'\n'
write_file_safe "${TARGET_DIR}/AGENTS.md" "$(render_template "${TEMPLATES_SRC}/AGENTS.md.tmpl")"
write_file_safe "${TARGET_DIR}/CLAUDE.md" $'@AGENTS.md\n'
write_file_safe "${TARGET_DIR}/GEMINI.md" $'Read and follow [AGENTS.md](AGENTS.md) as the single source of truth for this vault.\n'
write_file_safe "${TARGET_DIR}/.github/copilot-instructions.md" $'# Copilot Instructions\n\nRead and follow [AGENTS.md](../AGENTS.md) as the single source of truth for this vault.\n'
write_file_safe "${TARGET_DIR}/${OPS_DIR}/rules/golden-rules.md" "$(render_template "${TEMPLATES_SRC}/golden-rules.md.tmpl")"
write_file_safe "${TARGET_DIR}/${OPS_DIR}/memory/STATE.md" "$(render_template "${TEMPLATES_SRC}/STATE.md.tmpl")"
write_file_safe "${TARGET_DIR}/${OPS_DIR}/memory/SUMMARY.md" "$(render_template "${TEMPLATES_SRC}/SUMMARY.md.tmpl")"
write_file_safe "${TARGET_DIR}/${OPS_DIR}/memory/logs/META.md" $'# Logs\nShort-term per-agent daily logs (YYYY-MM-DD-<agent>.md), compacted into SUMMARY.md after compaction_days.\n'
write_file_safe "${TARGET_DIR}/${OPS_DIR}/memory/archive/META.md" $'# Archive\nOverflow tail moved from SUMMARY.md when it grows past ~60 lines.\n'

if [[ "$ADOPT" -eq 0 ]]; then
  log_file="${TARGET_DIR}/${OPS_DIR}/memory/logs/${INIT_DATE}-${AGENT_SLUG}.md"
  write_file_safe "$log_file" "# ${INIT_DATE} — ${AGENT_SLUG}"$'\n\n'"- [${AGENT_SLUG}] Initialized vault with **memtree.md** (domains: ${DOMAINS_INLINE}; ops: \`${OPS_DIR}/\`)."$'\n'
fi

# 4. Copy maintenance scripts
copy_script "indexer.sh"
copy_script "check-links.sh"
copy_script "graph.sh"

# 5. Generate initial index, link check, and graph
if [[ "$DRY_RUN" -eq 0 ]]; then
  printf '\nRunning initial checks...\n'
  (cd "$TARGET_DIR" && ./indexer.sh)
  (cd "$TARGET_DIR" && ./check-links.sh)
  (cd "$TARGET_DIR" && ./graph.sh)

  # 6. Check Git availability, repository status, and remote backup
  printf '\nGit status:\n'
  if ! command -v git >/dev/null 2>&1; then
    printf '  [warn] git is not installed. History is not versioned.\n'
    printf '         During 14-day compaction, move old logs to %s/memory/archive/ instead of deleting them.\n' "$OPS_DIR"
  else
    if git -C "$TARGET_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      remotes="$(git -C "$TARGET_DIR" remote 2>/dev/null || true)"
      if [[ -n "$remotes" ]]; then
        printf '  [ok]   Git repository detected with remote(s): %s\n' "$(printf '%s' "$remotes" | tr '\n' ' ' | sed 's/ $//')"
      else
        printf '  [warn] Local Git repository detected, but NO online remote is configured.\n'
        printf '         Your history is kept locally, but losing this machine/disk will lose it too.\n'
        printf '         Tip: add a remote later with: git remote add origin <url> && git push -u origin main\n'
      fi
    elif [[ "$GIT_INIT" -eq 1 ]]; then
      git -C "$TARGET_DIR" init -b main >/dev/null 2>&1 || git -C "$TARGET_DIR" init >/dev/null
      printf '  [init] Initialized local Git repository (no online remote yet).\n'
      printf '         Warning: without an online remote, losing this machine/disk will also lose your history.\n'
      printf '         Tip: commit locally now, then connect a remote (GitHub/GitLab/Gitea) when ready.\n'
    else
      printf '  [warn] git is installed, but this folder is not a Git repository yet.\n'
      printf '         Re-run with --git-init (or run `git init -b main`) to track history safely.\n'
      printf '         Without Git, move logs older than %s days to %s/memory/archive/ instead of deleting them.\n' "$COMPACTION_DAYS" "$OPS_DIR"
    fi
  fi

  printf '\nDone. Open AGENTS.md or index.html to explore your vault.\n'
else
  printf '\nDry-run complete. No files were written.\n'
fi
