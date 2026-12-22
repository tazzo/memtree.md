#!/usr/bin/env bash
# Deterministic 3-level directory indexer for memtree.md (pure Bash, no LLM, zero external runtime dependencies).
# Scans <domain>/<topic>/<item>/ (depth 1..3), enforces META.md + zero content files at levels 1-2,
# reads optional status: metadata, emits index.md, .index-timestamp, indexer-errors.log,
# memtree-docs.js (offline Markdown bundle for file:// viewing), and a self-contained interactive index.html
# with a built-in GitHub/Obsidian-style Markdown viewer (zero CDN dependencies).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${ROOT_DIR}/.memtree.conf"
INDEX_FILE="${ROOT_DIR}/index.md"
HTML_INDEX_FILE="${ROOT_DIR}/index.html"
DOCS_BUNDLE_FILE="${ROOT_DIR}/memtree-docs.js"
TIMESTAMP_FILE="${ROOT_DIR}/.index-timestamp"
ERROR_LOG="${ROOT_DIR}/indexer-errors.log"

# Defaults (overridable via plain key=value .memtree.conf; never executed as shell code)
VAULT_TITLE="$(basename "$ROOT_DIR")"
OPS_DIR="tech/ops"
EXCLUDE_DIRS=".git,.github,.worktrees"
COMPACTION_DAYS="14"
EMBED_MAX_KB="150"

if [[ -f "$CONF_FILE" ]]; then
  while IFS='=' read -r raw_k raw_v || [[ -n "${raw_k:-}" ]]; do
    raw_k="${raw_k%$'\r'}"
    raw_v="${raw_v%$'\r'}"
    raw_k="${raw_k#"${raw_k%%[![:space:]]*}"}"
    raw_k="${raw_k%"${raw_k##*[![:space:]]}"}"
    [[ -z "$raw_k" || "$raw_k" == \#* ]] && continue
    raw_v="${raw_v#"${raw_v%%[![:space:]]*}"}"
    raw_v="${raw_v%"${raw_v##*[![:space:]]}"}"
    case "$raw_k" in
      vault_title) [[ -n "$raw_v" ]] && VAULT_TITLE="$raw_v" ;;
      ops_dir) [[ -n "$raw_v" ]] && OPS_DIR="${raw_v%/}" ;;
      exclude_dirs) EXCLUDE_DIRS="$raw_v" ;;
      compaction_days) [[ "$raw_v" =~ ^[0-9]+$ ]] && COMPACTION_DAYS="$raw_v" ;;
      embed_max_kb) [[ "$raw_v" =~ ^[0-9]+$ ]] && EMBED_MAX_KB="$raw_v" ;;
    esac
  done < "$CONF_FILE"
fi

# Cross-platform ISO-8601 timestamp (GNU date and BSD/macOS date)
SCAN_TIMESTAMP="$(date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z)"

TMP_INDEX="$(mktemp)"
TMP_HTML="$(mktemp)"
TMP_NODES_JSON="$(mktemp)"
TMP_ERRORS="$(mktemp)"
TMP_DOC_PATHS="$(mktemp)"
TMP_DOCS_JS="$(mktemp)"
cleanup() {
  rm -f "$TMP_INDEX" "$TMP_HTML" "$TMP_NODES_JSON" "$TMP_ERRORS" "$TMP_DOC_PATHS" "$TMP_DOCS_JS"
}
trap cleanup EXIT

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\t'/\\t}"
  s="${s//<\//<\\/}"
  printf '%s' "$s"
}

# Fast awk JSON string encoder (literal replacement, safe on GNU awk, mawk, and BSD awk)
emit_json_file_string() {
  local fp="$1"
  awk '
    function esc(str,    out, i, c, n) {
      out = ""
      n = length(str)
      for (i = 1; i <= n; i++) {
        c = substr(str, i, 1)
        if (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else if (c == "\t") out = out "\\t"
        else if (c == "\r") continue
        else if (c == "/" && i > 1 && substr(str, i - 1, 1) == "<") out = out "\\/"
        else out = out c
      }
      return out
    }
    BEGIN { ORS = ""; print "\"" }
    {
      if (NR > 1) print "\\n"
      print esc($0)
    }
    END { print "\"" }
  ' "$fp"
}

# Extract optional status field (YAML frontmatter `status: archived` or standalone `Status: archived`).
extract_meta_status() {
  local meta_file="$1"
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*[Ss]tatus:[[:space:]]*([a-zA-Z0-9_-]+)[[:space:]]*$ ]]; then
      printf '%s' "$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
      return 0
    fi
  done < "$meta_file"
  printf '%s' ""
}

# Extract concise single-line description from META.md (skips YAML frontmatter, heading, status lines).
extract_meta_description() {
  local meta_file="$1"
  local line="" desc="" started=0 in_fm=0 line_no=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line_no=$((line_no + 1))
    if [[ "$line_no" -eq 1 && "$line" == "---" ]]; then
      in_fm=1; continue
    fi
    if [[ "$in_fm" -eq 1 ]]; then
      [[ "$line" == "---" ]] && in_fm=0
      continue
    fi
    if [[ "$line" =~ ^[[:space:]]*[Ss]tatus:[[:space:]]*[a-zA-Z0-9_-]+[[:space:]]*$ ]]; then
      continue
    fi
    if [[ "$started" -eq 0 && -z "${line//[[:space:]]/}" ]]; then
      continue
    fi
    if [[ "$started" -eq 0 && "$line" == \#* ]]; then
      started=1; continue
    fi
    started=1
    if [[ -z "${line//[[:space:]]/}" ]]; then
      [[ -n "$desc" ]] && break
      continue
    fi
    [[ "$line" == \#* ]] && break
    if [[ -n "$desc" ]]; then
      desc="${desc} ${line}"
    else
      desc="$line"
    fi
  done < "$meta_file"
  printf '%s' "$desc"
}

PRIORITIZED_MD_FILES=()
collect_prioritized_markdown_files() {
  local rel_path="$1"
  local abs_dir="${ROOT_DIR}/${rel_path}"
  local files=()
  local f="" base="" special=""

  PRIORITIZED_MD_FILES=()
  while IFS= read -r f; do
    base="${f##*/}"
    [[ "$base" == "META.md" ]] && continue
    files+=("$base")
  done < <(find "$abs_dir" -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort)

  [[ "${#files[@]}" -eq 0 ]] && return 0

  for special in "INDEX.md" "README.md" "STATE.md" "OPEN.md" "SUMMARY.md" "SKILL.md"; do
    for base in "${files[@]}"; do
      [[ "$base" == "$special" ]] && PRIORITIZED_MD_FILES+=("$base")
    done
  done
  for base in "${files[@]}"; do
    case "$base" in
      INDEX.md|README.md|STATE.md|OPEN.md|SUMMARY.md|SKILL.md) ;;
      *) PRIORITIZED_MD_FILES+=("$base") ;;
    esac
  done
}

format_markdown_files_cell() {
  local rel_path="$1"
  local total="${#PRIORITIZED_MD_FILES[@]}"
  local shown=0 out="" base=""
  if [[ "$total" -eq 0 ]]; then
    printf '%s' "—"; return 0
  fi
  for base in "${PRIORITIZED_MD_FILES[@]}"; do
    [[ "$shown" -ge 4 ]] && break
    [[ -n "$out" ]] && out="${out}, "
    out="${out}[${base}](${rel_path}/${base})"
    shown=$((shown + 1))
  done
  if [[ "$total" -gt "$shown" ]]; then
    out="${out} _(+$((total - shown)) more)_"
  fi
  printf '%s' "$out"
}

# Build dynamic find prune expression from exclude_dirs
find_prune_expr=( -name '.git' )
IFS=',' read -r -a EX_ARR <<< "$EXCLUDE_DIRS"
for ex in "${EX_ARR[@]}"; do
  ex="${ex#"${ex%%[![:space:]]*}"}"
  ex="${ex%"${ex##*[![:space:]]}"}"
  ex="${ex#/}"; ex="${ex%/}"
  [[ -z "$ex" || "$ex" == ".git" ]] && continue
  if [[ "$ex" == */* ]]; then
    find_prune_expr+=( -o -path "./${ex}" )
  else
    find_prune_expr+=( -o -name "$ex" )
  fi
done

dir_count=0
md_count=0
error_count=0
old_log_count=0
first_node=1

{
  printf '# %s — Global Directory Index\n\n' "$VAULT_TITLE"
  printf 'Generated deterministically by `./indexer.sh` (`<domain>/<topic>/<item>/`). Check `.index-timestamp` for scan freshness.\n\n'
  printf '| Directory | Status | Description | Key Files |\n'
  printf '| --- | --- | --- | --- |\n'
} > "$TMP_INDEX"

while IFS= read -r rel_path; do
  rel_path="${rel_path#./}"
  [[ -z "$rel_path" || "$rel_path" == "." ]] && continue

  dir_count=$((dir_count + 1))
  dir_name="${rel_path##*/}"
  slashes="${rel_path//[^\/]/}"
  depth=$(( ${#slashes} + 1 ))
  parent_path=""
  [[ "$depth" -gt 1 ]] && parent_path="${rel_path%/*}"
  domain_name="${rel_path%%/*}"
  meta_path="${ROOT_DIR}/${rel_path}/META.md"
  meta_missing=0
  meta_status=""
  issues_json=""
  issue_first=1

  add_issue() {
    local code="$1"
    local detail="$2"
    printf '%s %s %s\n' "$SCAN_TIMESTAMP" "$code" "$detail" >> "$TMP_ERRORS"
    error_count=$((error_count + 1))
    local sep=","
    [[ "$issue_first" -eq 1 ]] && { sep=""; issue_first=0; }
    issues_json="${issues_json}${sep}\"$(json_escape "${code}: ${detail}")\""
  }

  # Enforce metadata-only Levels 1 and 2 (only META.md, index.md, INDEX.md allowed)
  if [[ "$depth" -eq 1 || "$depth" -eq 2 ]]; then
    while IFS= read -r stray; do
      stray_base="${stray##*/}"
      case "$stray_base" in
        META.md|index.md|INDEX.md) ;;
        *) add_issue "CONTENT_AT_LEVEL_${depth}" "${rel_path}/${stray_base}" ;;
      esac
    done < <(find "${ROOT_DIR}/${rel_path}" -maxdepth 1 -type f | LC_ALL=C sort)
  fi

  if [[ -f "$meta_path" ]]; then
    desc="$(extract_meta_description "$meta_path")"
    meta_status="$(extract_meta_status "$meta_path")"
    if [[ -z "${desc//[[:space:]]/}" ]]; then
      desc="${dir_name} (empty META.md)"
      add_issue "EMPTY_META" "$rel_path"
      meta_missing=1
    fi
  else
    desc="${dir_name} (missing META.md)"
    add_issue "MISSING_META" "$rel_path"
    meta_missing=1
  fi

  status_md="—"
  status_val=""
  if [[ -n "$meta_status" ]]; then
    status_md="\`${meta_status}\`"
    status_val="$meta_status"
  elif [[ "$depth" -eq 3 ]]; then
    status_md="\`active\`"
    status_val="active"
  fi

  collect_prioritized_markdown_files "$rel_path"
  md_count=$((md_count + ${#PRIORITIZED_MD_FILES[@]}))

  # Collect Markdown files for offline viewer bundle (memtree-docs.js)
  for base in "${PRIORITIZED_MD_FILES[@]:-}"; do
    [[ -z "$base" ]] && continue
    printf '%s/%s\n' "$rel_path" "$base" >> "$TMP_DOC_PATHS"
  done

  sub_count="$(find "${ROOT_DIR}/${rel_path}" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d '[:space:]')"

  key_files="$(format_markdown_files_cell "$rel_path")"
  desc_md="${desc//|/\\|}"
  key_files="${key_files//|/\\|}"
  printf '| [`%s/`](%s/) | %s | %s | %s |\n' "$rel_path" "$rel_path" "$status_md" "$desc_md" "$key_files" >> "$TMP_INDEX"

  files_json=""
  f_first=1
  for base in "${PRIORITIZED_MD_FILES[@]:-}"; do
    [[ -z "$base" ]] && continue
    sep=","
    [[ "$f_first" -eq 1 ]] && { sep=""; f_first=0; }
    files_json="${files_json}${sep}\"$(json_escape "$base")\""
  done

  node_sep=","
  [[ "$first_node" -eq 1 ]] && { node_sep=""; first_node=0; }
  printf '%s{"path":"%s","name":"%s","domain":"%s","parent":"%s","depth":%d,"status":"%s","desc":"%s","files":[%s],"subCount":%d,"metaMissing":%s,"issues":[%s]}\n' \
    "$node_sep" \
    "$(json_escape "$rel_path")" \
    "$(json_escape "$dir_name")" \
    "$(json_escape "$domain_name")" \
    "$(json_escape "$parent_path")" \
    "$depth" \
    "$(json_escape "$status_val")" \
    "$(json_escape "$desc")" \
    "$files_json" \
    "$sub_count" \
    "$([[ "$meta_missing" -eq 1 ]] && printf 'true' || printf 'false')" \
    "$issues_json" >> "$TMP_NODES_JSON"
done < <(
  cd "$ROOT_DIR" && \
  find . -maxdepth 3 \( "${find_prune_expr[@]}" \) -prune -o -type d -print | LC_ALL=C sort
)

# Non-fatal compaction reminder for daily logs older than compaction_days (GNU + BSD date)
logs_dir="${ROOT_DIR}/${OPS_DIR}/memory/logs"
if [[ -d "$logs_dir" ]]; then
  cutoff="$(date -d "${COMPACTION_DAYS} days ago" +%Y-%m-%d 2>/dev/null || date -v-"${COMPACTION_DAYS}"d +%Y-%m-%d 2>/dev/null || true)"
  if [[ -n "$cutoff" ]]; then
    while IFS= read -r lf; do
      lbase="${lf##*/}"
      if [[ "$lbase" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})(-[a-z0-9-]+)?\.md$ ]]; then
        ldate="${BASH_REMATCH[1]}"
        if [[ "$ldate" < "$cutoff" ]]; then
          old_log_count=$((old_log_count + 1))
        fi
      fi
    done < <(find "$logs_dir" -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort)
  fi
fi

{
  printf '\n'
  printf -- '- Directories indexed (levels 1–3): %d\n' "$dir_count"
  printf -- '- Metadata/structure anomalies: %d (see `indexer-errors.log`)\n' "$error_count"
  if [[ "$old_log_count" -gt 0 ]]; then
    printf -- '- Compaction reminder: %d daily log file(s) in `%s/memory/logs/` older than %d days (compact into `%s/memory/SUMMARY.md`)\n' \
      "$old_log_count" "$OPS_DIR" "$COMPACTION_DAYS" "$OPS_DIR"
  fi
} >> "$TMP_INDEX"

# Build quickLinks JSON (only existing entry points)
quick_json=""
q_first=1
add_quick() {
  local label="$1"
  local href="$2"
  local sep=","
  [[ "$q_first" -eq 1 ]] && { sep=""; q_first=0; }
  quick_json="${quick_json}${sep}{\"label\":\"$(json_escape "$label")\",\"href\":\"$(json_escape "$href")\"}"
}
for pair in \
  "AGENTS.md|AGENTS.md" \
  "STATE.md|${OPS_DIR}/memory/STATE.md" \
  "SUMMARY.md|${OPS_DIR}/memory/SUMMARY.md" \
  "Rules|${OPS_DIR}/rules/golden-rules.md" \
  "Docs Index|tech/docs/INDEX.md" \
  "Backlog|backlog/META.md" \
  "index.md|index.md" \
  "Graph|graph.html" \
  "Links Log|link-errors.log"
do
  label="${pair%%|*}"
  href="${pair#*|}"
  if [[ -f "${ROOT_DIR}/${href}" || "$href" == "index.md" ]]; then
    add_quick "$label" "$href"
    if [[ "$href" == *.md ]]; then
      printf '%s\n' "$href" >> "$TMP_DOC_PATHS"
    fi
  fi
done

# Write offline Markdown bundle (memtree-docs.js) for instant rendering on file:// and http://
# Skips individual files larger than EMBED_MAX_KB so the bundle stays snappy.
embed_max_bytes=$((EMBED_MAX_KB * 1024))
embedded_count=0
skipped_big_count=0
printf 'window.MEMTREE_DOCS = {\n' > "$TMP_DOCS_JS"
doc_first=1
if [[ -s "$TMP_DOC_PATHS" ]]; then
  while IFS= read -r doc_rel; do
    [[ -z "$doc_rel" ]] && continue
    doc_abs="${ROOT_DIR}/${doc_rel}"
    [[ ! -f "$doc_abs" ]] && continue
    sz="$(wc -c < "$doc_abs" | tr -d '[:space:]')"
    if [[ "$sz" -gt "$embed_max_bytes" ]]; then
      skipped_big_count=$((skipped_big_count + 1))
      continue
    fi
    dsep=","
    [[ "$doc_first" -eq 1 ]] && { dsep=""; doc_first=0; }
    printf '%s"%s":' "$dsep" "$(json_escape "$doc_rel")" >> "$TMP_DOCS_JS"
    emit_json_file_string "$doc_abs" >> "$TMP_DOCS_JS"
    printf '\n' >> "$TMP_DOCS_JS"
    embedded_count=$((embedded_count + 1))
  done < <(LC_ALL=C sort -u "$TMP_DOC_PATHS")
fi
printf '};\n' >> "$TMP_DOCS_JS"

root_md_count="$(find "$ROOT_DIR" -maxdepth 1 -type f -name '*.md' | wc -l | tr -d '[:space:]')"
total_md_count=$((md_count + root_md_count))

# Emit self-contained index.html with built-in offline Markdown renderer.
{
  cat <<'HTML_TOP'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>memtree.md — Directory Index</title>
  <style>
    :root {
      --bg: #f6f7f9;
      --surface: #ffffff;
      --surface-2: #f1f3f7;
      --surface-hover: #edf1f7;
      --border: #e1e5ec;
      --border-strong: #cdd4e0;
      --text: #151921;
      --text-2: #3d4656;
      --muted: #6b7688;
      --accent: #2563eb;
      --accent-soft: #eff6ff;
      --ok: #15803d;
      --ok-soft: #ecfdf3;
      --warn: #b45309;
      --warn-soft: #fffbeb;
      --err: #b91c1c;
      --err-soft: #fef2f2;
      --code-bg: #f3f5f8;
      --shadow: 0 1px 2px rgba(15, 23, 42, 0.05);
      --radius: 10px;
      --radius-sm: 7px;
      --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      --sans: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    }
    [data-theme="dark"] {
      --bg: #0c1016;
      --surface: #131820;
      --surface-2: #19202b;
      --surface-hover: #1e2734;
      --border: #252f3f;
      --border-strong: #324055;
      --text: #e8edf4;
      --text-2: #c2ccd9;
      --muted: #7f8c9f;
      --accent: #60a5fa;
      --accent-soft: #17253d;
      --ok: #4ade80;
      --ok-soft: #0f291a;
      --warn: #fbbf24;
      --warn-soft: #2b210b;
      --err: #f87171;
      --err-soft: #2d1517;
      --code-bg: #0f141c;
      --shadow: none;
    }
    * { box-sizing: border-box; }
    html, body { margin: 0; padding: 0; }
    body {
      background: var(--bg);
      color: var(--text);
      font-family: var(--sans);
      font-size: 14px;
      line-height: 1.5;
      display: flex;
      flex-direction: column;
      min-height: 560px;
    }
    a { color: var(--accent); text-decoration: none; }
    a:hover { text-decoration: underline; }
    button { font-family: inherit; }

    /* Top Header */
    .topbar {
      background: var(--surface);
      border-bottom: 1px solid var(--border);
      padding: 11px 20px;
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 12px;
      position: sticky;
      top: 0;
      z-index: 20;
    }
    .brand { display: flex; align-items: center; gap: 10px; cursor: pointer; user-select: none; }
    .brand-mark {
      width: 28px; height: 28px; border-radius: 8px;
      background: linear-gradient(135deg, #2563eb, #0d9488);
      color: #fff; display: grid; place-items: center;
      font-weight: 700; font-size: 13px; font-family: var(--mono);
    }
    .brand h1 { margin: 0; font-size: 16px; font-weight: 680; letter-spacing: -0.02em; }
    .brand-sub { color: var(--muted); font-size: 11.5px; font-family: var(--mono); }
    .stats-row { display: flex; flex-wrap: wrap; gap: 6px; margin-left: 4px; }
    .pill {
      display: inline-flex; align-items: center; gap: 5px;
      padding: 3px 9px; border-radius: 999px; font-size: 11.5px; font-weight: 600;
      background: var(--surface-2); color: var(--text-2); border: 1px solid var(--border); white-space: nowrap;
    }
    .pill-ok { background: var(--ok-soft); color: var(--ok); border-color: transparent; }
    .pill-warn { background: var(--warn-soft); color: var(--warn); border-color: transparent; }
    .pill-err { background: var(--err-soft); color: var(--err); border-color: transparent; }
    .topbar-right { margin-left: auto; display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
    .qlink {
      font-size: 12px; font-weight: 500; padding: 4px 9px; border-radius: var(--radius-sm);
      color: var(--text-2); background: var(--surface-2); border: 1px solid var(--border); cursor: pointer;
    }
    .qlink:hover { color: var(--accent); border-color: var(--accent); background: var(--accent-soft); text-decoration: none; }
    .icon-btn {
      cursor: pointer; border: 1px solid var(--border); background: var(--surface-2);
      color: var(--text-2); border-radius: var(--radius-sm); padding: 4px 9px; font-size: 12px; font-weight: 500;
    }
    .icon-btn:hover { border-color: var(--border-strong); color: var(--text); }

    /* Split Workspace */
    .workspace { flex: 1; display: grid; grid-template-columns: minmax(280px, 330px) 1fr; min-height: 0; }
    .sidebar { background: var(--surface); border-right: 1px solid var(--border); display: flex; flex-direction: column; min-height: 0; }
    .sidebar-controls { padding: 12px; border-bottom: 1px solid var(--border); display: flex; flex-direction: column; gap: 8px; }
    .search-wrap { position: relative; }
    .search-input {
      width: 100%; padding: 8px 34px 8px 11px; border-radius: var(--radius-sm);
      border: 1px solid var(--border-strong); background: var(--bg); color: var(--text); font-size: 13px; outline: none;
    }
    .search-input:focus { border-color: var(--accent); box-shadow: 0 0 0 3px var(--accent-soft); }
    .search-kbd {
      position: absolute; right: 8px; top: 50%; transform: translateY(-50%);
      font-size: 11px; font-family: var(--mono); color: var(--muted);
      border: 1px solid var(--border); border-radius: 4px; padding: 0 5px; pointer-events: none;
    }
    .control-bar { display: flex; align-items: center; justify-content: space-between; gap: 6px; flex-wrap: wrap; }
    .status-chips { display: flex; gap: 4px; flex-wrap: wrap; }
    .chip {
      cursor: pointer; font-size: 11px; font-weight: 600; padding: 2px 8px;
      border-radius: 999px; border: 1px solid var(--border); background: transparent; color: var(--muted);
    }
    .chip.active { background: var(--accent); border-color: var(--accent); color: #fff; }
    .tree-actions { display: flex; gap: 4px; }
    .link-btn { cursor: pointer; background: none; border: none; color: var(--muted); font-size: 11.5px; padding: 2px 5px; border-radius: 5px; }
    .link-btn:hover { background: var(--surface-hover); color: var(--text); }

    /* Collapsible Tree */
    .tree-scroll { flex: 1; overflow-y: auto; padding: 8px 8px 24px; }
    .tree-empty { padding: 24px 12px; text-align: center; color: var(--muted); font-size: 13px; }
    .tree-group { margin-bottom: 2px; }
    .tree-row {
      display: flex; align-items: center; gap: 6px; padding: 5px 8px; border-radius: var(--radius-sm);
      cursor: pointer; user-select: none; color: var(--text); transition: background .12s;
    }
    .tree-row:hover { background: var(--surface-hover); }
    .tree-row.selected { background: var(--accent-soft); color: var(--accent); font-weight: 600; }
    .tree-row.has-issue .tree-label::after {
      content: "!"; display: inline-grid; place-items: center; width: 14px; height: 14px;
      border-radius: 999px; background: var(--err); color: #fff; font-size: 10px; font-weight: 700; margin-left: 6px; vertical-align: middle;
    }
    .tree-toggle {
      width: 18px; height: 18px; display: grid; place-items: center; border: none; background: transparent;
      color: var(--muted); cursor: pointer; padding: 0; border-radius: 4px; flex-shrink: 0; font-size: 11px; transition: transform .15s;
    }
    .tree-toggle:hover { background: var(--border); color: var(--text); }
    .tree-toggle.open { transform: rotate(90deg); }
    .tree-toggle.leaf { visibility: hidden; }
    .dot { width: 8px; height: 8px; border-radius: 999px; flex-shrink: 0; }
    .tree-label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-family: var(--mono); font-size: 12.5px; }
    .depth-1 > .tree-row .tree-label { font-family: var(--sans); font-weight: 650; font-size: 13px; }
    .depth-2 > .tree-row { padding-left: 22px; }
    .depth-3 > .tree-row { padding-left: 42px; }
    .tree-count { font-size: 11px; color: var(--muted); background: var(--surface-2); border-radius: 999px; padding: 1px 6px; flex-shrink: 0; }
    .tree-children { display: none; }
    .tree-children.open { display: block; }
    .status-dot-archived, .status-dot-paused { opacity: 0.48; }

    /* Main Panel */
    .main { overflow-y: auto; padding: 24px 32px 64px; max-width: 980px; width: 100%; }
    .breadcrumb { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; font-size: 12.5px; color: var(--muted); margin-bottom: 12px; font-family: var(--mono); }
    .breadcrumb button { background: none; border: none; padding: 0; color: var(--accent); cursor: pointer; font-family: var(--mono); font-size: 12.5px; }
    .breadcrumb button:hover { text-decoration: underline; }
    .detail-header { display: flex; flex-wrap: wrap; align-items: flex-start; justify-content: space-between; gap: 12px; margin-bottom: 14px; }
    .detail-title-wrap { min-width: 0; }
    .detail-title { margin: 0; font-size: 24px; font-weight: 700; letter-spacing: -0.025em; display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
    .detail-path { margin-top: 4px; font-family: var(--mono); font-size: 12.5px; color: var(--muted); }
    .detail-actions { display: flex; gap: 6px; flex-wrap: wrap; align-items: center; }
    .btn {
      display: inline-flex; align-items: center; gap: 6px; padding: 6px 12px; font-size: 12.5px; font-weight: 550;
      border-radius: var(--radius-sm); border: 1px solid var(--border-strong); background: var(--surface); color: var(--text); cursor: pointer; text-decoration: none;
    }
    .btn:hover { border-color: var(--accent); color: var(--accent); text-decoration: none; }
    .btn-active { background: var(--accent-soft); border-color: var(--accent); color: var(--accent); }
    .btn-primary { background: var(--accent); color: #fff; border-color: var(--accent); }
    .btn-primary:hover { opacity: 0.92; color: #fff; }
    .desc-card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
      padding: 16px 18px; margin-bottom: 20px; box-shadow: var(--shadow); color: var(--text-2); font-size: 14.5px; line-height: 1.55;
    }
    .alert-box { background: var(--err-soft); border: 1px solid rgba(185, 28, 28, 0.25); color: var(--err); border-radius: var(--radius); padding: 12px 16px; margin-bottom: 18px; font-size: 13px; }
    .alert-box ul { margin: 6px 0 0 18px; padding: 0; font-family: var(--mono); font-size: 12px; }
    .warn-box { background: var(--warn-soft); border: 1px solid rgba(180, 83, 9, 0.25); color: var(--warn); border-radius: var(--radius); padding: 12px 16px; margin-bottom: 18px; font-size: 13px; }
    .section-title { margin: 22px 0 10px; font-size: 12px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.06em; color: var(--muted); }
    .cards-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(230px, 1fr)); gap: 12px; }
    .card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 14px 16px;
      cursor: pointer; text-align: left; box-shadow: var(--shadow); transition: border-color .15s, transform .12s;
      display: flex; flex-direction: column; gap: 6px;
    }
    .card:hover { border-color: var(--accent); transform: translateY(-1px); }
    .card-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
    .card-title { font-weight: 650; font-size: 14px; color: var(--text); display: flex; align-items: center; gap: 7px; font-family: var(--mono); }
    .card-title.domain-font { font-family: var(--sans); font-size: 15px; }
    .card-desc { color: var(--text-2); font-size: 12.8px; line-height: 1.45; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
    .card-meta { margin-top: auto; padding-top: 4px; font-size: 11.5px; color: var(--muted); display: flex; gap: 10px; }
    .files-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr)); gap: 8px; }
    .file-card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius-sm); padding: 9px 12px;
      display: flex; align-items: center; gap: 8px; color: var(--text); font-family: var(--mono); font-size: 12.5px;
      cursor: pointer; text-align: left; width: 100%; transition: border-color .12s, background .12s;
    }
    .file-card:hover { border-color: var(--accent); background: var(--accent-soft); color: var(--accent); text-decoration: none; }
    .file-icon { color: var(--muted); font-size: 13px; flex-shrink: 0; }
    .file-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .footer-note { margin-top: 28px; padding-top: 14px; border-top: 1px solid var(--border); color: var(--muted); font-size: 12px; }

    /* Markdown Document Reader */
    .doc-shell {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
      padding: 28px 34px; box-shadow: var(--shadow);
    }
    .fm-box {
      display: flex; flex-wrap: wrap; gap: 8px; padding: 10px 14px; margin-bottom: 20px;
      background: var(--surface-2); border: 1px solid var(--border); border-radius: var(--radius-sm);
      font-size: 12px; font-family: var(--mono);
    }
    .fm-item { display: inline-flex; gap: 5px; align-items: center; }
    .fm-key { color: var(--muted); }
    .fm-val { color: var(--text); font-weight: 600; }
    .md-body { color: var(--text-2); font-size: 15px; line-height: 1.68; word-wrap: break-word; }
    .md-body > *:first-child { margin-top: 0; }
    .md-body h1, .md-body h2, .md-body h3, .md-body h4, .md-body h5, .md-body h6 {
      color: var(--text); font-weight: 700; letter-spacing: -0.02em; line-height: 1.3; margin: 1.5em 0 0.6em;
    }
    .md-body h1 { font-size: 1.75em; padding-bottom: 0.3em; border-bottom: 1px solid var(--border); }
    .md-body h2 { font-size: 1.38em; padding-bottom: 0.25em; border-bottom: 1px solid var(--border); }
    .md-body h3 { font-size: 1.15em; }
    .md-body p { margin: 0 0 1em; }
    .md-body ul, .md-body ol { margin: 0 0 1em; padding-left: 1.5em; }
    .md-body li { margin: 0.28em 0; }
    .md-body li.task-item { list-style: none; margin-left: -1.35em; display: flex; align-items: flex-start; gap: 8px; }
    .md-body li.task-item input[type="checkbox"] { margin-top: 5px; accent-color: var(--accent); }
    .md-body hr { border: none; border-top: 1px solid var(--border); margin: 1.8em 0; }
    .md-body strong { color: var(--text); font-weight: 650; }
    .md-body code {
      font-family: var(--mono); font-size: 0.87em; background: var(--code-bg);
      border: 1px solid var(--border); padding: 1px 5px; border-radius: 5px; color: var(--text);
    }
    .code-block {
      margin: 0 0 1.2em; border: 1px solid var(--border); border-radius: var(--radius-sm);
      background: var(--code-bg); overflow: hidden;
    }
    .code-head {
      display: flex; align-items: center; justify-content: space-between;
      padding: 5px 12px; border-bottom: 1px solid var(--border); background: var(--surface-2);
      font-size: 11.5px; font-family: var(--mono); color: var(--muted);
    }
    .code-copy {
      cursor: pointer; background: transparent; border: 1px solid var(--border);
      color: var(--text-2); border-radius: 5px; padding: 1px 8px; font-size: 11px;
    }
    .code-copy:hover { border-color: var(--accent); color: var(--accent); }
    .code-block pre { margin: 0; padding: 14px 16px; overflow-x: auto; font-family: var(--mono); font-size: 12.8px; line-height: 1.55; color: var(--text); }
    .code-block pre code { background: none; border: none; padding: 0; font-size: inherit; }
    .table-scroll { overflow-x: auto; margin: 0 0 1.2em; border: 1px solid var(--border); border-radius: var(--radius-sm); }
    .md-body table { width: 100%; border-collapse: collapse; font-size: 13.5px; }
    .md-body th {
      background: var(--surface-2); color: var(--text); font-weight: 650; text-align: left;
      padding: 9px 12px; border-bottom: 1px solid var(--border); white-space: nowrap;
    }
    .md-body td { padding: 8px 12px; border-bottom: 1px solid var(--border); vertical-align: top; }
    .md-body tr:last-child td { border-bottom: none; }
    .md-body blockquote {
      margin: 0 0 1.1em; padding: 10px 16px; border-left: 3px solid var(--accent);
      background: var(--surface-2); border-radius: 0 var(--radius-sm) var(--radius-sm) 0; color: var(--text-2);
    }
    .md-body blockquote > *:last-child { margin-bottom: 0; }
    .md-body blockquote.callout-warning, .md-body blockquote.callout-caution { border-left-color: var(--warn); background: var(--warn-soft); }
    .md-body blockquote.callout-important { border-left-color: #7c3aed; }
    .md-body blockquote.callout-tip { border-left-color: var(--ok); background: var(--ok-soft); }
    .callout-label { font-size: 11px; font-weight: 700; letter-spacing: 0.05em; text-transform: uppercase; margin-bottom: 4px; color: var(--text); }
    .md-body img { max-width: 100%; height: auto; border-radius: var(--radius-sm); border: 1px solid var(--border); margin: 0.5em 0; }
    .raw-view {
      margin: 0; padding: 16px; background: var(--code-bg); border: 1px solid var(--border);
      border-radius: var(--radius-sm); overflow-x: auto; font-family: var(--mono); font-size: 12.8px; line-height: 1.55;
      white-space: pre-wrap; color: var(--text);
    }

    @media (max-width: 820px) {
      .workspace { grid-template-columns: 1fr; }
      .sidebar { border-right: none; border-bottom: 1px solid var(--border); max-height: 360px; }
      .main { padding: 16px 14px 40px; }
      .doc-shell { padding: 18px 16px; }
      .topbar-right { margin-left: 0; }
    }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="brand" id="brand-home" title="Overview">
      <div class="brand-mark">mt</div>
      <div>
        <h1 id="vault-title">memtree.md</h1>
        <div class="brand-sub" id="scan-ts"></div>
      </div>
    </div>
    <div class="stats-row" id="stats-row"></div>
    <nav class="topbar-right" id="quick-nav" aria-label="Quick links"></nav>
  </header>

  <div class="workspace">
    <aside class="sidebar" aria-label="Vault directory tree">
      <div class="sidebar-controls">
        <div class="search-wrap">
          <input id="search" class="search-input" type="search" placeholder="Filter folders, files, descriptions..." autocomplete="off">
          <span class="search-kbd">/</span>
        </div>
        <div class="control-bar">
          <div class="status-chips" id="status-chips"></div>
          <div class="tree-actions">
            <button class="link-btn" id="btn-expand" type="button">Expand</button>
            <button class="link-btn" id="btn-collapse" type="button">Collapse</button>
          </div>
        </div>
      </div>
      <div class="tree-scroll" id="tree"></div>
    </aside>

    <main class="main" id="main"></main>
  </div>

  <script src="memtree-docs.js"></script>
  <script>
HTML_TOP
  printf '    window.MEMTREE_DATA = {"title":"%s","generatedAt":"%s","opsDir":"%s","compactionDays":%d,"embedMaxKb":%d,"stats":{"dirs":%d,"markdownFiles":%d,"errors":%d,"oldLogs":%d,"embeddedDocs":%d,"skippedBigDocs":%d},"quickLinks":[%s],"nodes":[\n' \
    "$(json_escape "$VAULT_TITLE")" \
    "$(json_escape "$SCAN_TIMESTAMP")" \
    "$(json_escape "$OPS_DIR")" \
    "$COMPACTION_DAYS" \
    "$EMBED_MAX_KB" \
    "$dir_count" \
    "$total_md_count" \
    "$error_count" \
    "$old_log_count" \
    "$embedded_count" \
    "$skipped_big_count" \
    "$quick_json"
  cat "$TMP_NODES_JSON"
  printf '    ]};\n'
  cat <<'HTML_BOTTOM'
  </script>
  <script>
    (function () {
      const DATA = window.MEMTREE_DATA;
      const DOCS = window.MEMTREE_DOCS || {};
      const PALETTE = ["#2563eb", "#0891b2", "#d97706", "#7c3aed", "#16a34a", "#0d9488", "#db2777", "#4f46e5"];
      const DOMAIN_COLORS = { life: "#d97706", work: "#0891b2", learning: "#7c3aed", tech: "#2563eb" };

      function colorFor(domain) {
        if (DOMAIN_COLORS[domain]) return DOMAIN_COLORS[domain];
        let h = 0;
        for (let i = 0; i < domain.length; i++) h = ((h << 5) - h + domain.charCodeAt(i)) | 0;
        DOMAIN_COLORS[domain] = PALETTE[Math.abs(h) % PALETTE.length];
        return DOMAIN_COLORS[domain];
      }

      function encodePath(p) {
        return p.split("/").map(encodeURIComponent).join("/");
      }

      function escHtml(s) {
        return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
      }

      function normalizeRel(baseFile, relTarget) {
        const clean = relTarget.split("#")[0].split("?")[0];
        const decoded = (() => { try { return decodeURIComponent(clean); } catch { return clean; } })();
        if (/^([a-z][a-z0-9+.-]*:|\/)/i.test(decoded)) return null;
        const baseParts = baseFile.includes("/") ? baseFile.split("/").slice(0, -1) : [];
        const parts = baseParts.concat(decoded.split("/"));
        const out = [];
        for (const p of parts) {
          if (!p || p === ".") continue;
          if (p === "..") out.pop();
          else out.push(p);
        }
        return out.join("/");
      }

      // ---- Built-in offline Markdown renderer (XSS-safe: escapes HTML first) ----
      function parseFrontmatter(raw) {
        const lines = raw.replace(/\r\n/g, "\n").split("\n");
        if (lines[0] !== "---") return { fm: null, body: raw.replace(/\r\n/g, "\n") };
        let end = -1;
        for (let i = 1; i < lines.length; i++) {
          if (lines[i] === "---") { end = i; break; }
        }
        if (end === -1) return { fm: null, body: raw.replace(/\r\n/g, "\n") };
        const fm = [];
        for (let i = 1; i < end; i++) {
          const idx = lines[i].indexOf(":");
          if (idx > 0) {
            fm.push([lines[i].slice(0, idx).trim(), lines[i].slice(idx + 1).trim()]);
          }
        }
        return { fm: fm.length ? fm : null, body: lines.slice(end + 1).join("\n") };
      }

      function renderInline(text, docPath) {
        const placeholders = [];
        const stash = (html) => {
          const token = `\x00${placeholders.length}\x00`;
          placeholders.push(html);
          return token;
        };

        // 1. Escape raw HTML first (prevents XSS)
        let s = escHtml(text);

        // 2. Inline code spans
        s = s.replace(/`([^`\n]+)`/g, (_, code) => stash(`<code>${code}</code>`));

        // 3. Images ![alt](src)
        s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (_, alt, src) => {
          const rawSrc = src.replace(/&amp;/g, "&");
          let href = rawSrc;
          if (!/^(https?:|data:|\/)/i.test(rawSrc)) {
            const resolved = normalizeRel(docPath, rawSrc);
            href = resolved ? encodePath(resolved) : rawSrc;
          }
          return stash(`<img src="${escHtml(href)}" alt="${alt}">`);
        });

        // 4. Links [label](href)
        s = s.replace(/\[([^\]]+)\]\((<[^>]+>|[^)\s]+)\)/g, (_, label, rawHref) => {
          const un = rawHref.replace(/^&lt;|&gt;$/g, "").replace(/&amp;/g, "&");
          if (/^https?:/i.test(un) || /^mailto:/i.test(un)) {
            return stash(`<a href="${escHtml(un)}" target="_blank" rel="noopener noreferrer">${label}</a>`);
          }
          if (un.startsWith("#")) {
            return stash(`<a href="${escHtml(un)}">${label}</a>`);
          }
          const resolved = normalizeRel(docPath, un);
          if (resolved && resolved.toLowerCase().endsWith(".md")) {
            return stash(`<a href="#doc=${encodeURIComponent(resolved)}" data-md-link="${escHtml(resolved)}">${label}</a>`);
          }
          if (resolved) {
            return stash(`<a href="${escHtml(encodePath(resolved))}">${label}</a>`);
          }
          return stash(`<a href="${escHtml(un)}">${label}</a>`);
        });

        // 5. Bold, italic, strikethrough
        s = s.replace(/\*\*\*([^*]+)\*\*\*/g, "<strong><em>$1</em></strong>");
        s = s.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
        s = s.replace(/__([^_]+)__/g, "<strong>$1</strong>");
        s = s.replace(/~~([^~]+)~~/g, "<del>$1</del>");
        s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\*)/g, "$1<em>$2</em>");
        s = s.replace(/(^|[^_\w])_([^_\n]+)_(?!_)/g, "$1<em>$2</em>");

        // Restore stashed HTML tokens
        s = s.replace(/\x00(\d+)\x00/g, (_, idx) => placeholders[Number(idx)] || "");
        return s;
      }

      function renderMarkdown(raw, docPath) {
        const lines = raw.replace(/\r\n/g, "\n").split("\n");
        const out = [];
        let i = 0;

        while (i < lines.length) {
          const line = lines[i];

          // Blank line
          if (!line.trim()) { i++; continue; }

          // Fenced code block ``` / ~~~
          const fenceMatch = line.match(/^\s*(```+|~~~+)\s*([a-zA-Z0-9_+-]*)/);
          if (fenceMatch) {
            const mark = fenceMatch[1].slice(0, 3);
            const lang = fenceMatch[2] || "text";
            const buf = [];
            i++;
            while (i < lines.length && !lines[i].match(new RegExp(`^\\s*${mark}`))) {
              buf.push(lines[i]);
              i++;
            }
            if (i < lines.length) i++;
            const codeEsc = escHtml(buf.join("\n"));
            out.push(
              `<div class="code-block"><div class="code-head"><span>${escHtml(lang)}</span>` +
              `<button class="code-copy" type="button">Copy</button></div><pre><code>${codeEsc}</code></pre></div>`
            );
            continue;
          }

          // Heading #..######
          const hMatch = line.match(/^(#{1,6})\s+(.*)$/);
          if (hMatch) {
            const lvl = hMatch[1].length;
            out.push(`<h${lvl}>${renderInline(hMatch[2].trim(), docPath)}</h${lvl}>`);
            i++; continue;
          }

          // Horizontal rule
          if (/^\s*([-*_])\s*\1\s*\1(\s*\1)*\s*$/.test(line)) {
            out.push("<hr>");
            i++; continue;
          }

          // GFM Table
          if (line.includes("|") && i + 1 < lines.length && /^\s*\|?\s*:?-{2,}:?(\s*\|\s*:?-{2,}:?)+\s*\|?\s*$/.test(lines[i + 1])) {
            const splitRow = (r) => r.trim().replace(/^\|/, "").replace(/\|$/, "").split(/(?<!\\)\|/).map(c => c.replace(/\\\|/g, "|").trim());
            const headers = splitRow(line);
            i += 2;
            const rows = [];
            while (i < lines.length && lines[i].trim() && lines[i].includes("|")) {
              rows.push(splitRow(lines[i]));
              i++;
            }
            let tbl = '<div class="table-scroll"><table><thead><tr>';
            for (const h of headers) tbl += `<th>${renderInline(h, docPath)}</th>`;
            tbl += "</tr></thead><tbody>";
            for (const r of rows) {
              tbl += "<tr>";
              for (let c = 0; c < headers.length; c++) {
                tbl += `<td>${renderInline(r[c] || "", docPath)}</td>`;
              }
              tbl += "</tr>";
            }
            tbl += "</tbody></table></div>";
            out.push(tbl);
            continue;
          }

          // Blockquote / GitHub Callout
          if (/^\s*>\s?/.test(line)) {
            const bq = [];
            while (i < lines.length && /^\s*>\s?/.test(lines[i])) {
              bq.push(lines[i].replace(/^\s*>\s?/, ""));
              i++;
            }
            let cls = "";
            let labelHtml = "";
            const cm = bq[0] && bq[0].match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*(.*)$/i);
            if (cm) {
              const kind = cm[1].toLowerCase();
              cls = ` class="callout-${kind}"`;
              labelHtml = `<div class="callout-label">${escHtml(cm[1])}</div>`;
              bq[0] = cm[2] || "";
            }
            out.push(`<blockquote${cls}>${labelHtml}${renderMarkdown(bq.join("\n"), docPath)}</blockquote>`);
            continue;
          }

          // Unordered / Task / Ordered list
          const ulMatch = line.match(/^(\s*)([-*+])\s+(.*)$/);
          const olMatch = line.match(/^(\s*)(\d+)\.\s+(.*)$/);
          if (ulMatch || olMatch) {
            const isOrdered = Boolean(olMatch);
            const tag = isOrdered ? "ol" : "ul";
            const items = [];
            while (i < lines.length) {
              const m = isOrdered
                ? lines[i].match(/^(\s*)\d+\.\s+(.*)$/)
                : lines[i].match(/^(\s*)[-*+]\s+(.*)$/);
              if (!m) break;
              const content = m[2];
              const task = !isOrdered && content.match(/^\[([ xX])\]\s+(.*)$/);
              if (task) {
                const checked = task[1].toLowerCase() === "x" ? " checked" : "";
                items.push(`<li class="task-item"><input type="checkbox" disabled${checked}><span>${renderInline(task[2], docPath)}</span></li>`);
              } else {
                items.push(`<li>${renderInline(content, docPath)}</li>`);
              }
              i++;
            }
            out.push(`<${tag}>${items.join("")}</${tag}>`);
            continue;
          }

          // Paragraph
          const p = [line];
          i++;
          while (
            i < lines.length &&
            lines[i].trim() &&
            !lines[i].match(/^(#{1,6}\s|\s*(```|~~~)|\s*>\s?|\s*[-*+]\s+|\s*\d+\.\s+|\s*([-*_])\s*\2\s*\2)/)
          ) {
            p.push(lines[i]);
            i++;
          }
          out.push(`<p>${renderInline(p.join(" "), docPath)}</p>`);
        }

        return out.join("\n");
      }

      function el(tag, attrs, ...children) {
        const node = document.createElement(tag);
        if (attrs) {
          for (const [k, v] of Object.entries(attrs)) {
            if (v === null || v === undefined || v === false) continue;
            if (k === "class") node.className = v;
            else if (k.startsWith("on") && typeof v === "function") node.addEventListener(k.slice(2), v);
            else if (v === true) node.setAttribute(k, "");
            else node.setAttribute(k, String(v));
          }
        }
        for (const c of children) {
          if (c === null || c === undefined || c === false) continue;
          node.appendChild(typeof c === "string" ? document.createTextNode(c) : c);
        }
        return node;
      }

      // Build lookup maps & tree
      const nodeMap = new Map();
      const childrenMap = new Map();
      const rootDomains = [];
      const statuses = new Set();
      let hasAnyIssue = false;

      for (const n of DATA.nodes) {
        nodeMap.set(n.path, n);
        if (!childrenMap.has(n.path)) childrenMap.set(n.path, []);
        if (n.status) statuses.add(n.status);
        if (n.issues && n.issues.length) hasAnyIssue = true;
      }
      for (const n of DATA.nodes) {
        if (n.depth === 1) rootDomains.push(n);
        else if (n.parent && childrenMap.has(n.parent)) childrenMap.get(n.parent).push(n);
      }

      function countItems(path) {
        const kids = childrenMap.get(path) || [];
        let total = 0;
        for (const k of kids) {
          if (k.depth === 3) total += 1;
          else total += countItems(k.path);
        }
        return total;
      }

      const expanded = new Set(rootDomains.map(d => d.path));
      let selectedPath = null;
      let activeDocPath = null;
      let showRaw = false;
      let statusFilter = "ALL";
      let query = "";

      // Theme
      const root = document.documentElement;
      const savedTheme = (() => { try { return localStorage.getItem("memtree-theme"); } catch { return null; } })();
      const prefersDark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
      root.setAttribute("data-theme", savedTheme || (prefersDark ? "dark" : "light"));

      document.title = `${DATA.title} — memtree.md Index`;
      document.getElementById("vault-title").textContent = DATA.title;
      document.getElementById("scan-ts").textContent = `indexed ${DATA.generatedAt.slice(0, 16).replace("T", " ")}`;

      const statsRow = document.getElementById("stats-row");
      statsRow.appendChild(el("span", { class: "pill" }, `${DATA.stats.dirs} dirs`));
      statsRow.appendChild(el("span", { class: "pill" }, `${DATA.stats.markdownFiles} notes`));
      statsRow.appendChild(
        el("span", { class: `pill ${DATA.stats.errors === 0 ? "pill-ok" : "pill-err"}` },
          `${DATA.stats.errors} ${DATA.stats.errors === 1 ? "issue" : "issues"}`)
      );
      if (DATA.stats.oldLogs > 0) {
        statsRow.appendChild(el("span", { class: "pill pill-warn" }, `${DATA.stats.oldLogs} logs >${DATA.compactionDays}d`));
      }

      const quickNav = document.getElementById("quick-nav");
      for (const q of DATA.quickLinks) {
        if (q.href.endsWith(".md")) {
          quickNav.appendChild(el("button", {
            class: "qlink",
            type: "button",
            onclick: () => openDoc(q.href)
          }, q.label));
        } else {
          quickNav.appendChild(el("a", { class: "qlink", href: encodePath(q.href) }, q.label));
        }
      }
      const themeBtn = el("button", {
        class: "icon-btn",
        type: "button",
        title: "Toggle light/dark theme",
        onclick: () => {
          const next = root.getAttribute("data-theme") === "dark" ? "light" : "dark";
          root.setAttribute("data-theme", next);
          try { localStorage.setItem("memtree-theme", next); } catch {}
          themeBtn.textContent = next === "dark" ? "Light" : "Dark";
        }
      }, root.getAttribute("data-theme") === "dark" ? "Light" : "Dark");
      quickNav.appendChild(themeBtn);

      // Chips
      const chipsEl = document.getElementById("status-chips");
      function renderChips() {
        chipsEl.innerHTML = "";
        const opts = ["ALL", ...Array.from(statuses).sort()];
        if (hasAnyIssue) opts.push("ISSUES");
        for (const opt of opts) {
          const label = opt === "ALL" ? "All" : (opt === "ISSUES" ? "Issues" : opt);
          chipsEl.appendChild(el("button", {
            class: `chip ${statusFilter === opt ? "active" : ""}`,
            type: "button",
            onclick: () => {
              statusFilter = opt;
              renderChips();
              renderTree();
              if (!selectedPath && !activeDocPath) renderOverview();
            }
          }, label));
        }
      }

      function matchesSelf(n) {
        if (statusFilter === "ISSUES" && (!n.issues || n.issues.length === 0)) return false;
        if (statusFilter !== "ALL" && statusFilter !== "ISSUES" && n.status !== statusFilter) return false;
        if (!query) return true;
        const hay = `${n.path} ${n.desc} ${n.status} ${(n.files || []).join(" ")}`.toLowerCase();
        return hay.includes(query);
      }

      function matchesBranch(n) {
        if (matchesSelf(n)) return true;
        return (childrenMap.get(n.path) || []).some(matchesBranch);
      }

      const treeEl = document.getElementById("tree");
      function renderNode(n) {
        if (!matchesBranch(n)) return null;
        const kids = (childrenMap.get(n.path) || []).filter(matchesBranch);
        const hasKids = kids.length > 0;
        const isOpen = hasKids && (query.length > 0 || statusFilter !== "ALL" || expanded.has(n.path));
        const issueFlag = n.issues && n.issues.length > 0;
        const badgeCount = n.depth === 1 ? countItems(n.path) : (n.depth === 2 ? (childrenMap.get(n.path) || []).length : (n.files || []).length);

        const toggleBtn = el("button", {
          class: `tree-toggle ${hasKids ? (isOpen ? "open" : "") : "leaf"}`,
          type: "button",
          "aria-label": hasKids ? "Toggle folder" : "",
          onclick: (e) => {
            e.stopPropagation();
            if (!hasKids) return;
            if (expanded.has(n.path)) expanded.delete(n.path);
            else expanded.add(n.path);
            renderTree();
          }
        }, "\u25B6");

        const row = el("div", {
          class: `tree-row ${selectedPath === n.path && !activeDocPath ? "selected" : ""} ${issueFlag ? "has-issue" : ""} ${n.status ? "status-dot-" + n.status : ""}`,
          onclick: () => selectNode(n.path, hasKids)
        },
          toggleBtn,
          n.depth <= 2 ? el("span", { class: "dot", style: `background:${colorFor(n.domain)}` }) : null,
          el("span", { class: "tree-label", title: `${n.path}/` }, n.name),
          badgeCount > 0 ? el("span", { class: "tree-count" }, String(badgeCount)) : null
        );

        const wrap = el("div", { class: `tree-group depth-${n.depth}` }, row);
        if (hasKids) {
          const childBox = el("div", { class: `tree-children ${isOpen ? "open" : ""}` });
          for (const k of kids) {
            const c = renderNode(k);
            if (c) childBox.appendChild(c);
          }
          wrap.appendChild(childBox);
        }
        return wrap;
      }

      function renderTree() {
        treeEl.innerHTML = "";
        let rendered = 0;
        for (const d of rootDomains) {
          const node = renderNode(d);
          if (node) { treeEl.appendChild(node); rendered++; }
        }
        if (rendered === 0) {
          treeEl.appendChild(el("div", { class: "tree-empty" }, "No matching folders or files."));
        }
      }

      function expandAncestors(dirPath) {
        let p = dirPath;
        while (p) {
          expanded.add(p);
          const pn = nodeMap.get(p);
          p = pn ? pn.parent : "";
        }
      }

      function selectNode(path, toggleIfSame = false) {
        activeDocPath = null;
        if (toggleIfSame && selectedPath === path) {
          if (expanded.has(path)) expanded.delete(path);
          else expanded.add(path);
        } else {
          const n = nodeMap.get(path);
          if (n && n.parent) expandAncestors(n.parent);
          if (toggleIfSame) expanded.add(path);
        }
        selectedPath = path;
        try { history.pushState(null, "", `#dir=${encodeURIComponent(path)}`); } catch {}
        renderTree();
        renderDetail(nodeMap.get(path));
      }

      async function openDoc(docPath) {
        activeDocPath = docPath;
        const parentDir = docPath.includes("/") ? docPath.split("/").slice(0, -1).join("/") : "";
        if (parentDir && nodeMap.has(parentDir)) {
          selectedPath = parentDir;
          expandAncestors(parentDir);
        }
        try { history.pushState(null, "", `#doc=${encodeURIComponent(docPath)}`); } catch {}
        renderTree();

        let content = Object.prototype.hasOwnProperty.call(DOCS, docPath) ? DOCS[docPath] : null;
        let loadError = null;
        if (content === null) {
          if (location.protocol === "http:" || location.protocol === "https:") {
            try {
              const res = await fetch(encodePath(docPath));
              if (res.ok) content = await res.text();
              else loadError = `HTTP ${res.status} while loading ${docPath}`;
            } catch (err) {
              loadError = String(err);
            }
          } else {
            loadError = `This file is not in the offline bundle (larger than ${DATA.embedMaxKb} KB or deeper than Level 3). Browser security blocks fetch() on file:// URLs.`;
          }
        }
        renderDoc(docPath, content, loadError);
      }

      const mainEl = document.getElementById("main");

      function statusBadge(status) {
        if (!status) return null;
        const cls = status === "active" ? "pill pill-ok" : (status === "paused" ? "pill pill-warn" : "pill");
        return el("span", { class: cls }, status);
      }

      function renderDoc(docPath, rawContent, loadError) {
        mainEl.innerHTML = "";
        mainEl.scrollTop = 0;

        // Breadcrumb
        const bc = el("div", { class: "breadcrumb" },
          el("button", { type: "button", onclick: () => { activeDocPath = null; selectedPath = null; renderOverview(); renderTree(); } }, DATA.title)
        );
        const parts = docPath.split("/");
        let acc = "";
        parts.forEach((p, idx) => {
          acc = acc ? `${acc}/${p}` : p;
          bc.appendChild(el("span", null, "/"));
          if (idx === parts.length - 1) {
            bc.appendChild(el("span", { style: "color:var(--text)" }, p));
          } else if (nodeMap.has(acc)) {
            const target = acc;
            bc.appendChild(el("button", { type: "button", onclick: () => selectNode(target) }, p));
          } else {
            bc.appendChild(el("span", null, p));
          }
        });
        mainEl.appendChild(bc);

        const parentDir = docPath.includes("/") ? docPath.split("/").slice(0, -1).join("/") : "";
        const copyBtn = el("button", {
          class: "btn",
          type: "button",
          onclick: () => {
            if (navigator.clipboard) {
              navigator.clipboard.writeText(docPath).catch(() => {});
              copyBtn.textContent = "Copied!";
              setTimeout(() => { copyBtn.textContent = "Copy path"; }, 1200);
            }
          }
        }, "Copy path");

        const toggleRawBtn = el("button", {
          class: `btn ${showRaw ? "btn-active" : ""}`,
          type: "button",
          onclick: () => { showRaw = !showRaw; renderDoc(docPath, rawContent, loadError); }
        }, showRaw ? "Rendered" : "Raw");

        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" }, parts[parts.length - 1]),
            el("div", { class: "detail-path" }, docPath)
          ),
          el("div", { class: "detail-actions" },
            parentDir && nodeMap.has(parentDir)
              ? el("button", { class: "btn", type: "button", onclick: () => selectNode(parentDir) }, "\u2190 Folder")
              : null,
            rawContent !== null ? toggleRawBtn : null,
            copyBtn,
            el("a", { class: "btn", href: encodePath(docPath), target: "_blank", rel: "noopener" }, "Open raw")
          )
        ));

        if (rawContent === null) {
          mainEl.appendChild(el("div", { class: "warn-box" },
            el("strong", null, "Preview unavailable offline: "),
            loadError || "Could not load file.",
            el("div", { style: "margin-top:8px;" },
              "Click ", el("strong", null, "Open raw"),
              " to view it directly, or run ", el("code", null, "python3 -m http.server"),
              " in the vault root to enable dynamic loading for any Markdown file."
            )
          ));
          return;
        }

        const shell = el("article", { class: "doc-shell" });
        if (showRaw) {
          shell.appendChild(el("pre", { class: "raw-view" }, rawContent));
        } else {
          const { fm, body } = parseFrontmatter(rawContent);
          if (fm) {
            const fmBox = el("div", { class: "fm-box" });
            for (const [k, v] of fm) {
              fmBox.appendChild(el("span", { class: "fm-item" },
                el("span", { class: "fm-key" }, `${k}:`),
                el("span", { class: "fm-val" }, v)
              ));
            }
            shell.appendChild(fmBox);
          }
          const mdDiv = el("div", { class: "md-body" });
          mdDiv.innerHTML = renderMarkdown(body, docPath);

          // Intercept internal .md links to render inside this viewer
          mdDiv.querySelectorAll("a[data-md-link]").forEach(a => {
            a.addEventListener("click", (e) => {
              e.preventDefault();
              openDoc(a.getAttribute("data-md-link"));
            });
          });
          // Wire code-block copy buttons
          mdDiv.querySelectorAll(".code-copy").forEach(btn => {
            btn.addEventListener("click", () => {
              const code = btn.closest(".code-block").querySelector("code").textContent;
              if (navigator.clipboard) {
                navigator.clipboard.writeText(code).catch(() => {});
                btn.textContent = "Copied!";
                setTimeout(() => { btn.textContent = "Copy"; }, 1200);
              }
            });
          });
          shell.appendChild(mdDiv);
        }
        mainEl.appendChild(shell);
      }

      function renderOverview() {
        selectedPath = null;
        activeDocPath = null;
        try { history.replaceState(null, "", location.pathname + location.search); } catch {}
        mainEl.innerHTML = "";

        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" }, DATA.title),
            el("div", { class: "detail-path" }, `3-level memtree.md vault · ${DATA.stats.embeddedDocs} notes ready for instant offline reading`)
          )
        ));

        if (DATA.stats.errors > 0) {
          const issueNodes = DATA.nodes.filter(n => n.issues && n.issues.length > 0);
          const list = el("ul");
          for (const n of issueNodes) for (const iss of n.issues) list.appendChild(el("li", null, iss));
          mainEl.appendChild(el("div", { class: "alert-box" },
            el("strong", null, `${DATA.stats.errors} metadata or structure ${DATA.stats.errors === 1 ? "issue" : "issues"} detected`),
            list
          ));
        }

        if (DATA.stats.oldLogs > 0) {
          mainEl.appendChild(el("div", { class: "warn-box" },
            el("strong", null, "Compaction reminder: "),
            `${DATA.stats.oldLogs} daily log file(s) in `, el("code", null, `${DATA.opsDir}/memory/logs/`),
            ` are older than ${DATA.compactionDays} days. Summarize them into `, el("code", null, `${DATA.opsDir}/memory/SUMMARY.md`), "."
          ));
        }

        mainEl.appendChild(el("div", { class: "section-title" }, `Domains (${rootDomains.length})`));
        const grid = el("div", { class: "cards-grid" });
        for (const d of rootDomains) {
          const topics = (childrenMap.get(d.path) || []).length;
          const items = countItems(d.path);
          grid.appendChild(el("button", {
            class: "card", type: "button",
            onclick: () => selectNode(d.path, true)
          },
            el("div", { class: "card-top" },
              el("div", { class: "card-title domain-font" },
                el("span", { class: "dot", style: `background:${colorFor(d.domain)}` }),
                d.name
              ),
              el("span", { class: "pill" }, `${items} items`)
            ),
            el("div", { class: "card-desc" }, d.desc),
            el("div", { class: "card-meta" },
              el("span", null, `${topics} ${topics === 1 ? "topic" : "topics"}`),
              el("span", null, `${d.path}/`)
            )
          ));
        }
        mainEl.appendChild(grid);

        mainEl.appendChild(el("div", { class: "footer-note" },
          "Tip: click any ", el("code", null, ".md"), " file to read it rendered right here (no raw text dumps). ",
          "Press ", el("code", null, "/"), " to filter folders, descriptions, and filenames."
        ));
      }

      function renderDetail(n) {
        if (!n) return renderOverview();
        mainEl.innerHTML = "";
        mainEl.scrollTop = 0;

        const bc = el("div", { class: "breadcrumb" },
          el("button", { type: "button", onclick: () => { renderOverview(); renderTree(); } }, DATA.title)
        );
        const parts = n.path.split("/");
        let acc = "";
        parts.forEach((p, idx) => {
          acc = acc ? `${acc}/${p}` : p;
          bc.appendChild(el("span", null, "/"));
          if (idx === parts.length - 1) bc.appendChild(el("span", { style: "color:var(--text)" }, p));
          else {
            const target = acc;
            bc.appendChild(el("button", { type: "button", onclick: () => selectNode(target) }, p));
          }
        });
        mainEl.appendChild(bc);

        const copyBtn = el("button", {
          class: "btn", type: "button",
          onclick: () => {
            if (navigator.clipboard) {
              navigator.clipboard.writeText(`${n.path}/`).catch(() => {});
              copyBtn.textContent = "Copied!";
              setTimeout(() => { copyBtn.textContent = "Copy path"; }, 1200);
            }
          }
        }, "Copy path");

        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" },
              el("span", { class: "dot", style: `background:${colorFor(n.domain)}; width:10px; height:10px;` }),
              n.name,
              statusBadge(n.status)
            ),
            el("div", { class: "detail-path" }, `${n.path}/ · Level ${n.depth}${n.subCount ? ` · ${n.subCount} subfolder${n.subCount === 1 ? "" : "s"}` : ""}`)
          ),
          el("div", { class: "detail-actions" },
            copyBtn,
            el("a", { class: "btn btn-primary", href: encodePath(`${n.path}/`) }, "Open folder")
          )
        ));

        if (n.issues && n.issues.length > 0) {
          const ul = el("ul");
          for (const iss of n.issues) ul.appendChild(el("li", null, iss));
          mainEl.appendChild(el("div", { class: "alert-box" },
            el("strong", null, "Metadata / structure anomalies"),
            ul
          ));
        }

        mainEl.appendChild(el("div", { class: "desc-card" }, n.desc));

        const kids = childrenMap.get(n.path) || [];
        if (kids.length > 0) {
          mainEl.appendChild(el("div", { class: "section-title" },
            n.depth === 1 ? `Topics (${kids.length})` : `Items (${kids.length})`
          ));
          const grid = el("div", { class: "cards-grid" });
          for (const k of kids) {
            const subItems = k.depth === 2 ? (childrenMap.get(k.path) || []).length : (k.files || []).length;
            grid.appendChild(el("button", {
              class: "card", type: "button",
              onclick: () => selectNode(k.path, true)
            },
              el("div", { class: "card-top" },
                el("div", { class: "card-title" }, k.name),
                k.status ? statusBadge(k.status) : el("span", { class: "pill" }, `${subItems}`)
              ),
              el("div", { class: "card-desc" }, k.desc),
              el("div", { class: "card-meta" },
                el("span", null, k.depth === 2 ? `${subItems} items` : `${subItems} notes`),
                k.subCount > 0 && k.depth === 3 ? el("span", null, `${k.subCount} subfolders`) : null
              )
            ));
          }
          mainEl.appendChild(grid);
        }

        const files = n.files || [];
        if (files.length > 0) {
          mainEl.appendChild(el("div", { class: "section-title" }, `Markdown Files (${files.length})`));
          const fgrid = el("div", { class: "files-grid" });
          for (const f of files) {
            const docPath = `${n.path}/${f}`;
            fgrid.appendChild(el("button", {
              class: "file-card", type: "button",
              onclick: () => openDoc(docPath)
            },
              el("span", { class: "file-icon" }, "\u25A4"),
              el("span", { class: "file-name", title: f }, f)
            ));
          }
          mainEl.appendChild(fgrid);
        }

        if (kids.length === 0 && files.length === 0) {
          mainEl.appendChild(el("div", { class: "footer-note" },
            n.subCount > 0
              ? `Contains ${n.subCount} deeper subfolder(s) (free structure below Level 3). Click "Open folder" to browse them.`
              : "No Markdown files directly in this folder yet."
          ));
        }
      }

      // Controls
      const searchEl = document.getElementById("search");
      searchEl.addEventListener("input", () => {
        query = searchEl.value.trim().toLowerCase();
        renderTree();
      });
      document.addEventListener("keydown", (e) => {
        if (e.key === "/" && document.activeElement !== searchEl && document.activeElement.tagName !== "INPUT") {
          e.preventDefault();
          searchEl.focus();
        } else if (e.key === "Escape" && document.activeElement === searchEl) {
          searchEl.value = "";
          query = "";
          searchEl.blur();
          renderTree();
        }
      });

      document.getElementById("btn-expand").addEventListener("click", () => {
        for (const n of DATA.nodes) if (n.depth <= 2) expanded.add(n.path);
        renderTree();
      });
      document.getElementById("btn-collapse").addEventListener("click", () => {
        expanded.clear();
        renderTree();
      });
      document.getElementById("brand-home").addEventListener("click", () => {
        renderOverview();
        renderTree();
      });

      function routeFromHash() {
        const h = location.hash ? location.hash.slice(1) : "";
        if (h.startsWith("doc=")) {
          openDoc(decodeURIComponent(h.slice(4)));
        } else if (h.startsWith("dir=")) {
          const p = decodeURIComponent(h.slice(4));
          if (nodeMap.has(p)) selectNode(p);
          else { renderTree(); renderOverview(); }
        } else if (h && nodeMap.has(decodeURIComponent(h))) {
          selectNode(decodeURIComponent(h));
        } else {
          renderTree();
          renderOverview();
        }
      }

      window.addEventListener("hashchange", routeFromHash);
      renderChips();
      routeFromHash();
    })();
  </script>
</body>
</html>
HTML_BOTTOM
} > "$TMP_HTML"

chmod 644 "$TMP_INDEX" "$TMP_HTML" "$TMP_DOCS_JS" "$TMP_ERRORS"
mv "$TMP_INDEX" "$INDEX_FILE"
mv "$TMP_HTML" "$HTML_INDEX_FILE"
mv "$TMP_DOCS_JS" "$DOCS_BUNDLE_FILE"
mv "$TMP_ERRORS" "$ERROR_LOG"
printf '%s\n' "$SCAN_TIMESTAMP" > "$TIMESTAMP_FILE"

printf 'Indexed %d directories at levels 1-3 (%d errors, %d logs older than %dd, %d notes bundled in memtree-docs.js%s).\n' \
  "$dir_count" "$error_count" "$old_log_count" "$COMPACTION_DAYS" "$embedded_count" \
  "$( [[ "$skipped_big_count" -gt 0 ]] && printf ', %d skipped >%dKB' "$skipped_big_count" "$EMBED_MAX_KB" || printf '' )"
