#!/usr/bin/env bash
# Deterministic directory indexer for memtree.md (pure Bash, no LLM, zero external runtime dependencies).
# - Governance & index.md stay strictly focused on Levels 1-3 (<domain>/<topic>/<item>/):
#   META.md required at Levels 1-3, zero content files allowed at Levels 1-2, optional status: metadata.
# - index.html is a full-depth offline vault explorer (all subdirectories and files at every depth,
#   with a built-in GitHub/Obsidian-style Markdown viewer + inline image preview + memtree-docs.js bundle).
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
BROWSE_DIRS=""
ALLOW_FILES_DIRS=""
IGNORE_MISSING_META_DIRS=""
COMPACTION_DAYS="14"
EXPLORER_MAX_DEPTH="6"
EMBED_MAX_KB="150"
EMBED_TOTAL_MAX_MB="4"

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
      browse_dirs) BROWSE_DIRS="$raw_v" ;;
      allow_files_dirs) ALLOW_FILES_DIRS="$raw_v" ;;
      ignore_missing_meta_dirs) IGNORE_MISSING_META_DIRS="$raw_v" ;;
      compaction_days) [[ "$raw_v" =~ ^[0-9]+$ ]] && COMPACTION_DAYS="$raw_v" ;;
      explorer_max_depth) [[ "$raw_v" =~ ^[0-9]+$ && "$raw_v" -ge 3 ]] && EXPLORER_MAX_DEPTH="$raw_v" ;;
      embed_max_kb) [[ "$raw_v" =~ ^[0-9]+$ ]] && EMBED_MAX_KB="$raw_v" ;;
      embed_total_max_mb) [[ "$raw_v" =~ ^[0-9]+$ ]] && EMBED_TOTAL_MAX_MB="$raw_v" ;;
    esac
  done < "$CONF_FILE"
fi

# Cross-platform ISO-8601 timestamp (GNU date and BSD/macOS date)
SCAN_TIMESTAMP="$(date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z)"

TMP_INDEX="$(mktemp)"
TMP_HTML="$(mktemp)"
TMP_NODES_JSON="$(mktemp)"
TMP_ERRORS="$(mktemp)"
TMP_DOC_PRIO="$(mktemp)"
TMP_DOC_REST="$(mktemp)"
TMP_DOCS_JS="$(mktemp)"
cleanup() {
  rm -f "$TMP_INDEX" "$TMP_HTML" "$TMP_NODES_JSON" "$TMP_ERRORS" "$TMP_DOC_PRIO" "$TMP_DOC_REST" "$TMP_DOCS_JS"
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

# Literal awk JSON string encoder (safe across GNU awk, mawk, and BSD awk)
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
OTHER_FILES=()
collect_dir_files() {
  local rel_path="$1"
  local depth="$2"
  local abs_dir="${ROOT_DIR}/${rel_path}"
  local md_raw=()
  local f="" base="" special=""

  PRIORITIZED_MD_FILES=()
  OTHER_FILES=()
  while IFS= read -r f; do
    base="${f##*/}"
    case "$base" in
      .*) continue ;;
    esac
    if [[ "$base" == *.md ]]; then
      # Keep META.md out of Level 1-3 listing tables; allow viewing it if present deeper
      [[ "$base" == "META.md" && "$depth" -le 3 ]] && continue
      md_raw+=("$base")
    else
      OTHER_FILES+=("$base")
    fi
  done < <(find "$abs_dir" -maxdepth 1 -type f | LC_ALL=C sort)

  if [[ "${#md_raw[@]}" -gt 0 ]]; then
    for special in "INDEX.md" "README.md" "STATE.md" "OPEN.md" "SUMMARY.md" "SKILL.md"; do
      for base in "${md_raw[@]}"; do
        [[ "$base" == "$special" ]] && PRIORITIZED_MD_FILES+=("$base")
      done
    done
    for base in "${md_raw[@]}"; do
      case "$base" in
        INDEX.md|README.md|STATE.md|OPEN.md|SUMMARY.md|SKILL.md) ;;
        *) PRIORITIZED_MD_FILES+=("$base") ;;
      esac
    done
  fi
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

path_in_csv() {
  local p="$1"
  local csv="$2"
  local entry=""
  [[ -z "$csv" ]] && return 1
  IFS=',' read -r -a _ENTRIES <<< "$csv"
  for entry in "${_ENTRIES[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    entry="${entry#/}"; entry="${entry%/}"
    [[ -z "$entry" ]] && continue
    if [[ "$p" == "$entry" || "$p" == "${entry}/"* ]]; then
      return 0
    fi
  done
  return 1
}

is_browse_dir_path() {
  path_in_csv "$1" "$BROWSE_DIRS"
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

l3_dir_count=0
all_dir_count=0
all_file_count=0
md_count=0
error_count=0
old_log_count=0
first_node=1

{
  printf '# %s — Global Directory Index (Levels 1–3)\n\n' "$VAULT_TITLE"
  printf 'Generated deterministically by `./indexer.sh` (`<domain>/<topic>/<item>/`). Open `index.html` for full-depth browsing across all subfolders and files.\n\n'
  printf '| Directory | Status | Description | Key Files |\n'
  printf '| --- | --- | --- | --- |\n'
} > "$TMP_INDEX"

# Full-depth scan (no maxdepth!) so index.html browses the entire tree.
# Governance rules (META.md, stray files at L1-2) and index.md apply strictly to depth 1-3.
while IFS= read -r rel_path; do
  rel_path="${rel_path#./}"
  [[ -z "$rel_path" || "$rel_path" == "." ]] && continue

  dir_name="${rel_path##*/}"
  # Skip hidden directories nested deeper (e.g. .venv, .cache)
  [[ "$dir_name" == .* ]] && continue

  all_dir_count=$((all_dir_count + 1))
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
  desc=""

  add_issue() {
    local code="$1"
    local detail="$2"
    printf '%s %s %s\n' "$SCAN_TIMESTAMP" "$code" "$detail" >> "$TMP_ERRORS"
    error_count=$((error_count + 1))
    local sep=","
    [[ "$issue_first" -eq 1 ]] && { sep=""; issue_first=0; }
    issues_json="${issues_json}${sep}\"$(json_escape "${code}: ${detail}")\""
  }

  is_browse=0
  if is_browse_dir_path "$rel_path"; then
    is_browse=1
    # Skip empty directories inside browse_dirs (Git does not track empty dirs, so clones won't have them)
    if [[ -z "$(find "${ROOT_DIR}/${rel_path}" -type f ! -name '.*' -print -quit)" ]]; then
      continue
    fi
  fi

  if [[ "$is_browse" -eq 1 ]]; then
    # Externally managed directory (e.g. backlog/): browsable in index.html, exempt from META.md/L1-2 lint
    if [[ -f "$meta_path" ]]; then
      desc="$(extract_meta_description "$meta_path")"
      meta_status="$(extract_meta_status "$meta_path")"
    fi
    [[ -z "$meta_status" && "$depth" -eq 1 ]] && meta_status="external"
  elif [[ "$depth" -le 3 ]]; then
    l3_dir_count=$((l3_dir_count + 1))

    # Enforce metadata-only Levels 1 and 2 (unless exempted via allow_files_dirs)
    if [[ ( "$depth" -eq 1 || "$depth" -eq 2 ) ]] && ! path_in_csv "$rel_path" "$ALLOW_FILES_DIRS"; then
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
        if path_in_csv "$rel_path" "$IGNORE_MISSING_META_DIRS"; then
          desc="$dir_name"
        else
          desc="${dir_name} (empty META.md)"
          add_issue "EMPTY_META" "$rel_path"
          meta_missing=1
        fi
      fi
    else
      if path_in_csv "$rel_path" "$IGNORE_MISSING_META_DIRS"; then
        desc="$dir_name"
      else
        desc="${dir_name} (missing META.md)"
        add_issue "MISSING_META" "$rel_path"
        meta_missing=1
      fi
    fi
  else
    # Depth 4+: free internal structure, META.md optional, never flagged as an error
    if [[ -f "$meta_path" ]]; then
      desc="$(extract_meta_description "$meta_path")"
      meta_status="$(extract_meta_status "$meta_path")"
    fi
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

  collect_dir_files "$rel_path" "$depth"
  md_count=$((md_count + ${#PRIORITIZED_MD_FILES[@]}))
  all_file_count=$((all_file_count + ${#PRIORITIZED_MD_FILES[@]} + ${#OTHER_FILES[@]}))

  # Collect Markdown paths for offline viewer bundle (priority: L1-3, browse_dirs & active docs)
  for base in "${PRIORITIZED_MD_FILES[@]:-}"; do
    [[ -z "$base" ]] && continue
    doc_rel="${rel_path}/${base}"
    if [[ "$is_browse" -eq 1 || "$depth" -le 3 || "$doc_rel" == "${OPS_DIR}/memory/STATE.md" || "$doc_rel" == "${OPS_DIR}/memory/SUMMARY.md" || "$doc_rel" == "${OPS_DIR}/rules/"* ]]; then
      printf '%s\n' "$doc_rel" >> "$TMP_DOC_PRIO"
    elif [[ "$doc_rel" != "${OPS_DIR}/memory/archive/"* ]]; then
      printf '%s\n' "$doc_rel" >> "$TMP_DOC_REST"
    fi
  done

  # index.md stays compact (governed Levels 1-3 only)
  if [[ "$is_browse" -eq 0 && "$depth" -le 3 ]]; then
    key_files="$(format_markdown_files_cell "$rel_path")"
    desc_md="${desc//|/\\|}"
    key_files="${key_files//|/\\|}"
    printf '| [`%s/`](%s/) | %s | %s | %s |\n' "$rel_path" "$rel_path" "$status_md" "$desc_md" "$key_files" >> "$TMP_INDEX"
  fi

  files_json=""
  f_first=1
  for base in "${PRIORITIZED_MD_FILES[@]:-}"; do
    [[ -z "$base" ]] && continue
    sep=","
    [[ "$f_first" -eq 1 ]] && { sep=""; f_first=0; }
    files_json="${files_json}${sep}\"$(json_escape "$base")\""
  done

  other_json=""
  o_first=1
  for base in "${OTHER_FILES[@]:-}"; do
    [[ -z "$base" ]] && continue
    sep=","
    [[ "$o_first" -eq 1 ]] && { sep=""; o_first=0; }
    other_json="${other_json}${sep}\"$(json_escape "$base")\""
  done

  node_sep=","
  [[ "$first_node" -eq 1 ]] && { node_sep=""; first_node=0; }
  printf '%s{"path":"%s","name":"%s","domain":"%s","parent":"%s","depth":%d,"status":"%s","external":%s,"desc":"%s","files":[%s],"otherFiles":[%s],"metaMissing":%s,"issues":[%s]}\n' \
    "$node_sep" \
    "$(json_escape "$rel_path")" \
    "$(json_escape "$dir_name")" \
    "$(json_escape "$domain_name")" \
    "$(json_escape "$parent_path")" \
    "$depth" \
    "$(json_escape "$status_val")" \
    "$([[ "$is_browse" -eq 1 ]] && printf 'true' || printf 'false')" \
    "$(json_escape "$desc")" \
    "$files_json" \
    "$other_json" \
    "$([[ "$meta_missing" -eq 1 ]] && printf 'true' || printf 'false')" \
    "$issues_json" >> "$TMP_NODES_JSON"
done < <(
  cd "$ROOT_DIR" && \
  find . -maxdepth "$EXPLORER_MAX_DEPTH" \( "${find_prune_expr[@]}" \) -prune -o -type d -print | LC_ALL=C sort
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
  printf -- '- Directories indexed (levels 1–3): %d (total tree: %d dirs, %d files)\n' "$l3_dir_count" "$all_dir_count" "$all_file_count"
  printf -- '- Metadata/structure anomalies: %d (see `indexer-errors.log`)\n' "$error_count"
  if [[ "$old_log_count" -gt 0 ]]; then
    printf -- '- Compaction reminder: %d daily log file(s) in `%s/memory/logs/` older than %d days (compact into `%s/memory/SUMMARY.md`)\n' \
      "$old_log_count" "$OPS_DIR" "$COMPACTION_DAYS" "$OPS_DIR"
  fi
} >> "$TMP_INDEX"

# Quick links (only existing entry points)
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
  "Links Log|link-errors.log"
do
  label="${pair%%|*}"
  href="${pair#*|}"
  if [[ -f "${ROOT_DIR}/${href}" || "$href" == "index.md" ]]; then
    add_quick "$label" "$href"
    [[ "$href" == *.md ]] && printf '%s\n' "$href" >> "$TMP_DOC_PRIO"
  fi
done

# Build memtree-docs.js bundle (priority docs first, then deeper active docs, capped by EMBED_TOTAL_MAX_MB)
embed_max_bytes=$((EMBED_MAX_KB * 1024))
embed_total_max_bytes=$((EMBED_TOTAL_MAX_MB * 1024 * 1024))
embedded_count=0
embedded_bytes=0
skipped_big_count=0

printf 'window.MEMTREE_DOCS = {\n' > "$TMP_DOCS_JS"
doc_first=1
for list_file in "$TMP_DOC_PRIO" "$TMP_DOC_REST"; do
  [[ ! -s "$list_file" ]] && continue
  while IFS= read -r doc_rel; do
    [[ -z "$doc_rel" ]] && continue
    doc_abs="${ROOT_DIR}/${doc_rel}"
    [[ ! -f "$doc_abs" ]] && continue
    sz="$(wc -c < "$doc_abs" | tr -d '[:space:]')"
    if [[ "$sz" -gt "$embed_max_bytes" ]]; then
      skipped_big_count=$((skipped_big_count + 1))
      continue
    fi
    if [[ $((embedded_bytes + sz)) -gt "$embed_total_max_bytes" ]]; then
      skipped_big_count=$((skipped_big_count + 1))
      continue
    fi
    dsep=","
    [[ "$doc_first" -eq 1 ]] && { dsep=""; doc_first=0; }
    printf '%s"%s":' "$dsep" "$(json_escape "$doc_rel")" >> "$TMP_DOCS_JS"
    emit_json_file_string "$doc_abs" >> "$TMP_DOCS_JS"
    printf '\n' >> "$TMP_DOCS_JS"
    embedded_count=$((embedded_count + 1))
    embedded_bytes=$((embedded_bytes + sz))
  done < <(LC_ALL=C sort -u "$list_file")
done
printf '};\n' >> "$TMP_DOCS_JS"

root_md_count="$(find "$ROOT_DIR" -maxdepth 1 -type f -name '*.md' | wc -l | tr -d '[:space:]')"
total_md_count=$((md_count + root_md_count))

# Emit self-contained index.html with full-depth explorer + offline Markdown/image viewer.
{
  cat <<'HTML_TOP'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>memtree.md — Vault Explorer</title>
  <style>
    :root {
      --bg: #f8f7f4;
      --surface: #ffffff;
      --surface-2: #f2f0eb;
      --surface-hover: #eae7e0;
      --border: #e5e2da;
      --border-strong: #d3cfc4;
      --text: #1c1917;
      --text-2: #3f3a36;
      --muted: #706a62;
      --accent: #1d4ed8;
      --accent-soft: #eef2ff;
      --ok: #15803d;
      --ok-soft: #ecfdf3;
      --warn: #b45309;
      --warn-soft: #fffbeb;
      --err: #b91c1c;
      --err-soft: #fef2f2;
      --code-bg: #f4f2ed;
      --shadow: 0 1px 2px rgba(28, 25, 23, 0.05);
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
      background: var(--bg); color: var(--text); font-family: var(--sans);
      font-size: 14px; line-height: 1.5; display: flex; flex-direction: column; min-height: 560px;
    }
    a { color: var(--accent); text-decoration: none; }
    a:hover { text-decoration: underline; }
    button { font-family: inherit; }

    /* Top Header */
    .topbar {
      background: var(--surface); border-bottom: 1px solid var(--border); padding: 11px 20px;
      display: flex; flex-wrap: wrap; align-items: center; gap: 12px; position: sticky; top: 0; z-index: 20;
    }
    .brand { display: flex; align-items: center; gap: 10px; cursor: pointer; user-select: none; }
    .brand-mark {
      width: 28px; height: 28px; border-radius: 8px;
      background: linear-gradient(135deg, #2563eb, #0d9488);
      color: #fff; display: grid; place-items: center; font-weight: 700; font-size: 13px; font-family: var(--mono);
    }
    .brand h1 { margin: 0; font-size: 16px; font-weight: 680; letter-spacing: -0.02em; }
    .brand-sub { color: var(--muted); font-size: 11.5px; font-family: var(--mono); }
    .stats-row { display: flex; flex-wrap: wrap; gap: 6px; margin-left: 4px; }
    .pill {
      display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px;
      font-size: 11.5px; font-weight: 600; background: var(--surface-2); color: var(--text-2);
      border: 1px solid var(--border); white-space: nowrap;
    }
    .pill-ok { background: var(--ok-soft); color: var(--ok); border-color: transparent; }
    .pill-warn { background: var(--warn-soft); color: var(--warn); border-color: transparent; }
    .pill-err { background: var(--err-soft); color: var(--err); border-color: transparent; }
    .pill-ext { font-family: var(--mono); font-size: 10.5px; padding: 1px 6px; text-transform: uppercase; }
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
    .workspace { flex: 1; display: grid; grid-template-columns: minmax(290px, 340px) 1fr; min-height: 0; }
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

    /* Full-depth Collapsible Tree */
    .tree-scroll { flex: 1; overflow-y: auto; padding: 8px 8px 28px; }
    .tree-empty { padding: 24px 12px; text-align: center; color: var(--muted); font-size: 13px; }
    .ft-panel {
      margin: 0 0 10px; padding: 6px; border: 1px solid var(--border);
      border-radius: var(--radius-sm); background: var(--surface-2);
    }
    .ft-head {
      font-size: 10.5px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.04em;
      color: var(--muted); padding: 2px 6px 6px; display: flex; justify-content: space-between; gap: 6px; flex-wrap: wrap;
    }
    .ft-item {
      display: block; width: 100%; min-width: 0; text-align: left; cursor: pointer;
      border: 1px solid transparent; background: transparent; color: var(--text);
      padding: 6px; border-radius: 6px; margin-bottom: 2px;
    }
    .ft-item:hover, .ft-item.active { background: var(--surface-hover); border-color: var(--border); }
    .ft-item.active { background: var(--accent-soft); border-color: var(--accent); }
    .ft-path {
      font-family: var(--mono); font-size: 11px; font-weight: 600; color: var(--accent);
      overflow-wrap: anywhere; line-height: 1.3;
    }
    .ft-line { color: var(--muted); font-weight: 500; }
    .ft-snip {
      font-size: 11.5px; color: var(--text-2); line-height: 1.35; margin-top: 2px;
      overflow-wrap: anywhere; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden;
    }
    .ft-snip mark { background: var(--warn-soft); color: var(--warn); padding: 0 2px; border-radius: 3px; font-weight: 600; }
    .tree-group { margin-bottom: 1px; }
    .tree-row {
      display: flex; align-items: center; gap: 5px; padding: 4px 8px; border-radius: var(--radius-sm);
      cursor: pointer; user-select: none; color: var(--text); transition: background .12s;
    }
    .tree-row:hover { background: var(--surface-hover); }
    .tree-row.selected { background: var(--accent-soft); color: var(--accent); font-weight: 600; }
    .tree-row.has-issue .tree-label::after {
      content: "!"; display: inline-grid; place-items: center; width: 14px; height: 14px;
      border-radius: 999px; background: var(--err); color: #fff; font-size: 10px; font-weight: 700; margin-left: 6px; vertical-align: middle;
    }
    .tree-toggle {
      width: 17px; height: 17px; display: grid; place-items: center; border: none; background: transparent;
      color: var(--muted); cursor: pointer; padding: 0; border-radius: 4px; flex-shrink: 0; font-size: 10px; transition: transform .15s;
    }
    .tree-toggle:hover { background: var(--border); color: var(--text); }
    .tree-toggle.open { transform: rotate(90deg); }
    .tree-toggle.leaf { visibility: hidden; }
    .dot { width: 8px; height: 8px; border-radius: 999px; flex-shrink: 0; }
    .folder-icon { font-size: 12px; color: var(--muted); flex-shrink: 0; }
    .tree-label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-family: var(--mono); font-size: 12.2px; }
    .depth-1 > .tree-row .tree-label { font-family: var(--sans); font-weight: 650; font-size: 13px; }
    .depth-4plus > .tree-row .tree-label { color: var(--text-2); font-size: 12px; }
    .tree-count { font-size: 10.5px; color: var(--muted); background: var(--surface-2); border-radius: 999px; padding: 1px 6px; flex-shrink: 0; }
    .tree-children { display: none; }
    .tree-children.open { display: block; }
    .status-dot-archived, .status-dot-paused { opacity: 0.5; }

    /* Main Panel */
    .main { overflow-y: auto; padding: 24px 32px 64px; max-width: 1020px; width: 100%; }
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
      padding: 15px 18px; margin-bottom: 20px; box-shadow: var(--shadow); color: var(--text-2); font-size: 14.5px; line-height: 1.55;
    }
    .alert-box { background: var(--err-soft); border: 1px solid rgba(185, 28, 28, 0.25); color: var(--err); border-radius: var(--radius); padding: 12px 16px; margin-bottom: 18px; font-size: 13px; }
    .alert-box ul { margin: 6px 0 0 18px; padding: 0; font-family: var(--mono); font-size: 12px; }
    .warn-box { background: var(--warn-soft); border: 1px solid rgba(180, 83, 9, 0.25); color: var(--warn); border-radius: var(--radius); padding: 12px 16px; margin-bottom: 18px; font-size: 13px; }
    .section-title { margin: 22px 0 10px; font-size: 12px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.06em; color: var(--muted); }
    .cards-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(225px, 1fr)); gap: 11px; }
    .card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 13px 15px;
      cursor: pointer; text-align: left; box-shadow: var(--shadow); transition: border-color .15s, transform .12s;
      display: flex; flex-direction: column; gap: 6px;
    }
    .card:hover { border-color: var(--accent); transform: translateY(-1px); }
    .card-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
    .card-title { font-weight: 650; font-size: 13.5px; color: var(--text); display: flex; align-items: center; gap: 7px; font-family: var(--mono); word-break: break-word; }
    .card-title.domain-font { font-family: var(--sans); font-size: 15px; }
    .card-desc { color: var(--text-2); font-size: 12.6px; line-height: 1.45; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
    .card-meta { margin-top: auto; padding-top: 4px; font-size: 11.5px; color: var(--muted); display: flex; gap: 10px; flex-wrap: wrap; }
    .files-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(230px, 1fr)); gap: 8px; }
    .file-card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius-sm); padding: 9px 12px;
      display: flex; align-items: center; justify-content: space-between; gap: 8px; color: var(--text);
      font-family: var(--mono); font-size: 12.2px; cursor: pointer; text-align: left; width: 100%;
      transition: border-color .12s, background .12s;
    }
    .file-card:hover { border-color: var(--accent); background: var(--accent-soft); color: var(--accent); text-decoration: none; }
    .file-left { display: flex; align-items: center; gap: 8px; min-width: 0; }
    .file-icon { color: var(--muted); font-size: 13px; flex-shrink: 0; }
    .file-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .footer-note { margin-top: 28px; padding-top: 14px; border-top: 1px solid var(--border); color: var(--muted); font-size: 12px; }

    /* Document & Image Viewer */
    .doc-shell { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 28px 34px; box-shadow: var(--shadow); }
    .img-shell { text-align: center; }
    .img-shell img { max-width: 100%; max-height: 75vh; height: auto; border-radius: var(--radius-sm); border: 1px solid var(--border); }
    .fm-box {
      display: flex; flex-wrap: wrap; gap: 8px; padding: 10px 14px; margin-bottom: 20px;
      background: var(--surface-2); border: 1px solid var(--border); border-radius: var(--radius-sm); font-size: 12px; font-family: var(--mono);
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
    .md-body a {
      color: var(--accent);
      text-decoration: underline;
      text-decoration-color: color-mix(in srgb, var(--accent) 45%, transparent);
      text-underline-offset: 2px;
      text-decoration-thickness: 1px;
    }
    .md-body a:hover {
      text-decoration-color: var(--accent);
    }
    .md-body a[target="_blank"]::after {
      content: "\2197";
      font-size: 0.78em;
      margin-left: 2px;
      opacity: 0.75;
    }
    .md-body code { font-family: var(--mono); font-size: 0.87em; background: var(--code-bg); border: 1px solid var(--border); padding: 1px 5px; border-radius: 5px; color: var(--text); }
    .md-body a code {
      color: var(--accent);
      background: var(--accent-soft);
      border-color: color-mix(in srgb, var(--accent) 35%, transparent);
    }
    .md-body a:hover code {
      border-color: var(--accent);
    }
    .code-block { margin: 0 0 1.2em; border: 1px solid var(--border); border-radius: var(--radius-sm); background: var(--code-bg); overflow: hidden; }
    .code-head {
      display: flex; align-items: center; justify-content: space-between; padding: 5px 12px;
      border-bottom: 1px solid var(--border); background: var(--surface-2); font-size: 11.5px; font-family: var(--mono); color: var(--muted);
    }
    .code-copy { cursor: pointer; background: transparent; border: 1px solid var(--border); color: var(--text-2); border-radius: 5px; padding: 1px 8px; font-size: 11px; }
    .code-copy:hover { border-color: var(--accent); color: var(--accent); }
    .code-block pre { margin: 0; padding: 14px 16px; overflow-x: auto; font-family: var(--mono); font-size: 12.8px; line-height: 1.55; color: var(--text); }
    .code-block pre code { background: none; border: none; padding: 0; font-size: inherit; }
    .table-scroll { overflow-x: auto; margin: 0 0 1.2em; border: 1px solid var(--border); border-radius: var(--radius-sm); }
    .md-body table { width: 100%; border-collapse: collapse; font-size: 13.5px; }
    .md-body th { background: var(--surface-2); color: var(--text); font-weight: 650; text-align: left; padding: 9px 12px; border-bottom: 1px solid var(--border); white-space: nowrap; }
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
      margin: 0; padding: 16px; background: var(--code-bg); border: 1px solid var(--border); border-radius: var(--radius-sm);
      overflow-x: auto; font-family: var(--mono); font-size: 12.8px; line-height: 1.55; white-space: pre-wrap; color: var(--text);
    }

    /* Inline Links & Backlinks Panel */
    .conn-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 12px; margin-top: 18px; }
    .conn-card {
      background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius);
      padding: 14px 16px; box-shadow: var(--shadow);
    }
    .conn-title {
      margin: 0 0 10px; font-size: 11.5px; font-weight: 700; text-transform: uppercase;
      letter-spacing: 0.06em; color: var(--muted); display: flex; align-items: center; justify-content: space-between;
    }
    .conn-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 5px; }
    .conn-btn {
      width: 100%; text-align: left; cursor: pointer; background: transparent;
      border: 1px solid transparent; border-radius: var(--radius-sm); padding: 5px 8px;
      color: var(--accent); font-family: var(--mono); font-size: 12px;
      display: flex; flex-direction: column; gap: 1px; transition: background .12s, border-color .12s;
    }
    .conn-btn:hover { background: var(--accent-soft); border-color: color-mix(in srgb, var(--accent) 30%, transparent); }
    .conn-sub { font-size: 10.5px; color: var(--muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .conn-empty { color: var(--muted); font-size: 12.5px; }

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
          <input id="search" class="search-input" type="search" placeholder="Search folders, files & text..." autocomplete="off">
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
  printf '    window.MEMTREE_DATA = {"title":"%s","generatedAt":"%s","opsDir":"%s","compactionDays":%d,"embedMaxKb":%d,"stats":{"dirs":%d,"l3Dirs":%d,"allFiles":%d,"markdownFiles":%d,"errors":%d,"oldLogs":%d,"embeddedDocs":%d,"skippedBigDocs":%d},"quickLinks":[%s],"nodes":[\n' \
    "$(json_escape "$VAULT_TITLE")" \
    "$(json_escape "$SCAN_TIMESTAMP")" \
    "$(json_escape "$OPS_DIR")" \
    "$COMPACTION_DAYS" \
    "$EMBED_MAX_KB" \
    "$all_dir_count" \
    "$l3_dir_count" \
    "$all_file_count" \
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
      const IMG_EXT = /\.(png|jpe?g|webp|gif|svg)$/i;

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

      function fileExt(name) {
        const idx = name.lastIndexOf(".");
        return idx > 0 ? name.slice(idx + 1).toLowerCase() : "file";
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

      // ---- Built-in offline Markdown renderer (XSS-safe) ----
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
          if (idx > 0) fm.push([lines[i].slice(0, idx).trim(), lines[i].slice(idx + 1).trim()]);
        }
        return { fm: fm.length ? fm : null, body: lines.slice(end + 1).join("\n") };
      }

      function renderInline(text, docPath) {
        const placeholders = [];
        const stash = (html) => {
          const token = `\uE000${placeholders.length}\uE001`;
          placeholders.push(html);
          return token;
        };
        let s = escHtml(text);
        s = s.replace(/`([^`\n]+)`/g, (_, code) => stash(`<code>${code}</code>`));
        s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (_, alt, src) => {
          const rawSrc = src.replace(/&amp;/g, "&");
          let href = rawSrc;
          if (!/^(https?:|data:|\/)/i.test(rawSrc)) {
            const resolved = normalizeRel(docPath, rawSrc);
            href = resolved ? encodePath(resolved) : rawSrc;
          }
          return stash(`<img src="${escHtml(href)}" alt="${alt}">`);
        });
        s = s.replace(/\[([^\]]+)\]\((<[^>]+>|[^)\s]+)\)/g, (_, label, rawHref) => {
          const un = rawHref.replace(/^&lt;|&gt;$/g, "").replace(/&amp;/g, "&");
          if (/^https?:/i.test(un) || /^mailto:/i.test(un)) {
            return stash(`<a href="${escHtml(un)}" target="_blank" rel="noopener noreferrer">${label}</a>`);
          }
          if (un.startsWith("#")) return stash(`<a href="${escHtml(un)}">${label}</a>`);
          const resolved = normalizeRel(docPath, un);
          if (resolved && resolved.toLowerCase().endsWith(".md")) {
            return stash(`<a href="#doc=${encodeURIComponent(resolved)}" data-md-link="${escHtml(resolved)}">${label}</a>`);
          }
          if (resolved && IMG_EXT.test(resolved)) {
            return stash(`<a href="#img=${encodeURIComponent(resolved)}" data-img-link="${escHtml(resolved)}">${label}</a>`);
          }
          if (resolved) return stash(`<a href="${escHtml(encodePath(resolved))}">${label}</a>`);
          return stash(`<a href="${escHtml(un)}">${label}</a>`);
        });
        s = s.replace(/\*\*\*([^*]+)\*\*\*/g, "<strong><em>$1</em></strong>");
        s = s.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
        s = s.replace(/__([^_]+)__/g, "<strong>$1</strong>");
        s = s.replace(/~~([^~]+)~~/g, "<del>$1</del>");
        s = s.replace(/(^|[^*\w])\*([^*\n]+)\*(?!\*)/g, "$1<em>$2</em>");
        s = s.replace(/(^|[^_\w])_([^_\n]+)_(?!_)/g, "$1<em>$2</em>");
        let guard = 0;
        while (/\uE000\d+\uE001/.test(s) && guard++ < 10) {
          s = s.replace(/\uE000(\d+)\uE001/g, (_, idx) => placeholders[Number(idx)] || "");
        }
        return s;
      }

      function renderMarkdown(raw, docPath) {
        const lines = raw.replace(/\r\n/g, "\n").split("\n");
        const out = [];
        let i = 0;
        while (i < lines.length) {
          const line = lines[i];
          if (!line.trim()) { i++; continue; }
          const fenceMatch = line.match(/^\s*(```+|~~~+)\s*([a-zA-Z0-9_+-]*)/);
          if (fenceMatch) {
            const mark = fenceMatch[1].slice(0, 3);
            const lang = fenceMatch[2] || "text";
            const buf = [];
            i++;
            while (i < lines.length && !lines[i].match(new RegExp(`^\\s*${mark}`))) { buf.push(lines[i]); i++; }
            if (i < lines.length) i++;
            out.push(
              `<div class="code-block"><div class="code-head"><span>${escHtml(lang)}</span>` +
              `<button class="code-copy" type="button">Copy</button></div><pre><code>${escHtml(buf.join("\n"))}</code></pre></div>`
            );
            continue;
          }
          const hMatch = line.match(/^(#{1,6})\s+(.*)$/);
          if (hMatch) {
            const lvl = hMatch[1].length;
            out.push(`<h${lvl}>${renderInline(hMatch[2].trim(), docPath)}</h${lvl}>`);
            i++; continue;
          }
          if (/^\s*([-*_])\s*\1\s*\1(\s*\1)*\s*$/.test(line)) { out.push("<hr>"); i++; continue; }
          if (line.includes("|") && i + 1 < lines.length && /^\s*\|?\s*:?-{2,}:?(\s*\|\s*:?-{2,}:?)+\s*\|?\s*$/.test(lines[i + 1])) {
            const splitRow = (r) => r.trim().replace(/^\|/, "").replace(/\|$/, "").split(/(?<!\\)\|/).map(c => c.replace(/\\\|/g, "|").trim());
            const headers = splitRow(line);
            i += 2;
            const rows = [];
            while (i < lines.length && lines[i].trim() && lines[i].includes("|")) { rows.push(splitRow(lines[i])); i++; }
            let tbl = '<div class="table-scroll"><table><thead><tr>';
            for (const h of headers) tbl += `<th>${renderInline(h, docPath)}</th>`;
            tbl += "</tr></thead><tbody>";
            for (const r of rows) {
              tbl += "<tr>";
              for (let c = 0; c < headers.length; c++) tbl += `<td>${renderInline(r[c] || "", docPath)}</td>`;
              tbl += "</tr>";
            }
            out.push(tbl + "</tbody></table></div>");
            continue;
          }
          if (/^\s*>\s?/.test(line)) {
            const bq = [];
            while (i < lines.length && /^\s*>\s?/.test(lines[i])) { bq.push(lines[i].replace(/^\s*>\s?/, "")); i++; }
            let cls = "", labelHtml = "";
            const cm = bq[0] && bq[0].match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*(.*)$/i);
            if (cm) {
              cls = ` class="callout-${cm[1].toLowerCase()}"`;
              labelHtml = `<div class="callout-label">${escHtml(cm[1])}</div>`;
              bq[0] = cm[2] || "";
            }
            out.push(`<blockquote${cls}>${labelHtml}${renderMarkdown(bq.join("\n"), docPath)}</blockquote>`);
            continue;
          }
          const ulMatch = line.match(/^(\s*)([-*+])\s+(.*)$/);
          const olMatch = line.match(/^(\s*)(\d+)\.\s+(.*)$/);
          if (ulMatch || olMatch) {
            const isOrdered = Boolean(olMatch);
            const tag = isOrdered ? "ol" : "ul";
            const items = [];
            while (i < lines.length) {
              const m = isOrdered ? lines[i].match(/^(\s*)\d+\.\s+(.*)$/) : lines[i].match(/^(\s*)[-*+]\s+(.*)$/);
              if (!m) break;
              const task = !isOrdered && m[2].match(/^\[([ xX])\]\s+(.*)$/);
              if (task) {
                items.push(`<li class="task-item"><input type="checkbox" disabled${task[1].toLowerCase() === "x" ? " checked" : ""}><span>${renderInline(task[2], docPath)}</span></li>`);
              } else {
                items.push(`<li>${renderInline(m[2], docPath)}</li>`);
              }
              i++;
            }
            out.push(`<${tag}>${items.join("")}</${tag}>`);
            continue;
          }
          const p = [line];
          i++;
          while (i < lines.length && lines[i].trim() && !lines[i].match(/^(#{1,6}\s|\s*(```|~~~)|\s*>\s?|\s*[-*+]\s+|\s*\d+\.\s+|\s*([-*_])\s*\2\s*\2)/)) {
            p.push(lines[i]); i++;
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

      // ---- Build offline Links & Backlinks index directly from MEMTREE_DOCS ----
      const outLinksMap = new Map();
      const backlinksMap = new Map();

      function extractMdLinks(raw, docPath) {
        const found = new Set();
        const lines = raw.replace(/\r\n/g, "\n").split("\n");
        let fence = "";
        for (const line of lines) {
          const fm = line.match(/^\s*(```|~~~)/);
          if (fm) {
            if (!fence) fence = fm[1];
            else if (fence === fm[1]) fence = "";
            continue;
          }
          if (fence) continue;
          const clean = line.replace(/`[^`]*`/g, "");
          const re = /\[[^\]]*\]\((<[^>]+>|[^)\s]+)\)/g;
          let m;
          while ((m = re.exec(clean)) !== null) {
            const target = m[1].replace(/^<|>$/g, "");
            if (/^(https?:|mailto:|data:|tel:|#)/i.test(target)) continue;
            const resolved = normalizeRel(docPath, target);
            if (resolved && resolved.toLowerCase().endsWith(".md") && resolved !== docPath) {
              found.add(resolved);
            }
          }
        }
        return Array.from(found).sort();
      }

      for (const [src, raw] of Object.entries(DOCS)) {
        const targets = extractMdLinks(raw, src);
        outLinksMap.set(src, targets);
        for (const tgt of targets) {
          if (!backlinksMap.has(tgt)) backlinksMap.set(tgt, []);
          backlinksMap.get(tgt).push(src);
        }
      }
      for (const [, list] of backlinksMap) list.sort();

      function renderConnectionsPanel(docPath) {
        const outs = (outLinksMap.get(docPath) || []).filter(p => Object.prototype.hasOwnProperty.call(DOCS, p) || p.endsWith(".md"));
        const ins = backlinksMap.get(docPath) || [];
        if (outs.length === 0 && ins.length === 0) return null;

        const makeCard = (title, items, emptyText) => {
          const card = el("div", { class: "conn-card" },
            el("div", { class: "conn-title" },
              el("span", null, title),
              el("span", { class: "pill" }, String(items.length))
            )
          );
          if (items.length === 0) {
            card.appendChild(el("div", { class: "conn-empty" }, emptyText));
            return card;
          }
          const ul = el("ul", { class: "conn-list" });
          for (const target of items) {
            const name = target.split("/").pop();
            const dir = target.includes("/") ? target.split("/").slice(0, -1).join("/") : "/";
            ul.appendChild(el("li", null,
              el("button", {
                class: "conn-btn",
                type: "button",
                title: target,
                onclick: () => openDoc(target)
              },
                el("span", null, name),
                el("span", { class: "conn-sub" }, dir)
              )
            ));
          }
          card.appendChild(ul);
          return card;
        };

        return el("section", { class: "conn-grid", "aria-label": "Links and backlinks" },
          makeCard("Links to", outs, "No internal Markdown links."),
          makeCard("Backlinks (cited by)", ins, "No other bundled note links here.")
        );
      }

      // Build full-depth tree maps
      const nodeMap = new Map();
      const childrenMap = new Map();
      const rootDomains = [];
      const statuses = new Set();
      let hasAnyIssue = false;

      for (const n of DATA.nodes) {
        nodeMap.set(n.path, n);
        childrenMap.set(n.path, []);
        if (n.status) statuses.add(n.status);
        if (n.issues && n.issues.length) hasAnyIssue = true;
      }
      for (const n of DATA.nodes) {
        if (n.depth === 1) rootDomains.push(n);
        else if (n.parent && childrenMap.has(n.parent)) childrenMap.get(n.parent).push(n);
      }

      function countFilesRec(path) {
        const n = nodeMap.get(path);
        let total = (n.files ? n.files.length : 0) + (n.otherFiles ? n.otherFiles.length : 0);
        for (const k of (childrenMap.get(path) || [])) total += countFilesRec(k.path);
        return total;
      }

      function countItemsInDomain(path) {
        let total = 0;
        for (const t of (childrenMap.get(path) || [])) {
          total += (childrenMap.get(t.path) || []).length;
        }
        return total;
      }

      // Calm default: Domains expanded, Topics & deeper subfolders collapsed until clicked or searched
      const expanded = new Set(rootDomains.map(d => d.path));
      let selectedPath = null;
      let activeDocPath = null;
      let showRaw = false;
      let statusFilter = "ALL";
      let query = "";

      const root = document.documentElement;
      const savedTheme = (() => { try { return localStorage.getItem("memtree-theme"); } catch { return null; } })();
      const prefersDark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
      root.setAttribute("data-theme", savedTheme || (prefersDark ? "dark" : "light"));

      document.title = `${DATA.title} — memtree.md Explorer`;
      document.getElementById("vault-title").textContent = DATA.title;
      document.getElementById("scan-ts").textContent = `indexed ${DATA.generatedAt.slice(0, 16).replace("T", " ")}`;

      const statsRow = document.getElementById("stats-row");
      statsRow.appendChild(el("span", { class: "pill" }, `${DATA.stats.dirs} dirs`));
      statsRow.appendChild(el("span", { class: "pill" }, `${DATA.stats.allFiles} files`));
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
          quickNav.appendChild(el("button", { class: "qlink", type: "button", onclick: () => openDoc(q.href) }, q.label));
        } else {
          quickNav.appendChild(el("a", { class: "qlink", href: encodePath(q.href) }, q.label));
        }
      }
      const themeBtn = el("button", {
        class: "icon-btn", type: "button", title: "Toggle light/dark theme",
        "aria-label": "Toggle light/dark theme",
        onclick: () => {
          const next = root.getAttribute("data-theme") === "dark" ? "light" : "dark";
          root.setAttribute("data-theme", next);
          try { localStorage.setItem("memtree-theme", next); } catch {}
          themeBtn.textContent = next === "dark" ? "\u2600 Light" : "\u263E Dark";
        }
      }, root.getAttribute("data-theme") === "dark" ? "\u2600 Light" : "\u263E Dark");
      quickNav.appendChild(themeBtn);

      const chipsEl = document.getElementById("status-chips");
      function renderChips() {
        chipsEl.innerHTML = "";
        const opts = ["ALL", ...Array.from(statuses).sort()];
        if (hasAnyIssue) opts.push("ISSUES");
        for (const opt of opts) {
          const label = opt === "ALL" ? "All" : (opt === "ISSUES" ? "Issues" : opt);
          chipsEl.appendChild(el("button", {
            class: `chip ${statusFilter === opt ? "active" : ""}`, type: "button",
            onclick: () => {
              statusFilter = opt;
              renderChips();
              renderTree();
              if (!selectedPath && !activeDocPath) renderOverview();
            }
          }, label));
        }
      }

      // Lazy full-text search index over bundled Markdown docs (offline-safe, zero load overhead).
      let docSearchCache = null;
      const FT_MIN_LEN = 2;
      const FT_MAX_RESULTS = 25;

      function ensureDocSearchCache() {
        if (docSearchCache) return docSearchCache;
        docSearchCache = [];
        for (const [docPath, raw] of Object.entries(DOCS)) {
          if (typeof raw !== "string") continue;
          const parentDir = docPath.includes("/") ? docPath.split("/").slice(0, -1).join("/") : "";
          const node = nodeMap.get(parentDir);
          docSearchCache.push({
            path: docPath,
            lower: raw.toLowerCase(),
            raw,
            status: node ? (node.status || "") : "",
            hasIssues: Boolean(node && node.issues && node.issues.length > 0),
          });
        }
        return docSearchCache;
      }

      function nodeMatchesStatus(n) {
        if (statusFilter === "ISSUES") return Boolean(n.issues && n.issues.length > 0);
        if (statusFilter !== "ALL") return n.status === statusFilter;
        return true;
      }

      function docMatchesContent(docPath, q) {
        if (!q || q.length < FT_MIN_LEN) return false;
        const raw = Object.prototype.hasOwnProperty.call(DOCS, docPath) ? DOCS[docPath] : null;
        return typeof raw === "string" && raw.toLowerCase().includes(q);
      }

      function searchDocContents(q) {
        if (!q || q.length < FT_MIN_LEN) return { total: 0, items: [] };
        const cache = ensureDocSearchCache();
        const items = [];
        let total = 0;
        for (const entry of cache) {
          if (statusFilter === "ISSUES" && !entry.hasIssues) continue;
          if (statusFilter !== "ALL" && statusFilter !== "ISSUES" && entry.status !== statusFilter) continue;
          const idx = entry.lower.indexOf(q);
          if (idx === -1) continue;
          total++;
          if (items.length >= FT_MAX_RESULTS) continue;
          const lineNo = entry.raw.slice(0, idx).split("\n").length;
          const lineStart = entry.raw.lastIndexOf("\n", idx - 1) + 1;
          const lineEndRaw = entry.raw.indexOf("\n", idx);
          const lineEnd = lineEndRaw === -1 ? entry.raw.length : lineEndRaw;
          const fullLine = entry.raw.slice(lineStart, lineEnd).replace(/\s+/g, " ").trim();
          const matchInLine = fullLine.toLowerCase().indexOf(q);
          const winStart = matchInLine > 40 ? matchInLine - 36 : 0;
          const winEnd = Math.min(fullLine.length, winStart + 115);
          const slice = (winStart > 0 ? "…" : "") + fullLine.slice(winStart, winEnd) + (winEnd < fullLine.length ? "…" : "");
          items.push({ path: entry.path, line: lineNo, snippet: slice });
        }
        return { total, items };
      }

      function renderSnippetHtml(snippet, q) {
        const idx = snippet.toLowerCase().indexOf(q);
        if (idx === -1) return escHtml(snippet);
        return escHtml(snippet.slice(0, idx)) + "<mark>" + escHtml(snippet.slice(idx, idx + q.length)) + "</mark>" + escHtml(snippet.slice(idx + q.length));
      }

      function matchesSelf(n) {
        if (!nodeMatchesStatus(n)) return false;
        if (!query) return true;
        const hay = `${n.path} ${n.desc} ${n.status} ${(n.files || []).join(" ")} ${(n.otherFiles || []).join(" ")}`.toLowerCase();
        if (hay.includes(query)) return true;
        if (query.length >= FT_MIN_LEN && n.files && n.files.length > 0) {
          for (const fname of n.files) {
            if (docMatchesContent(`${n.path}/${fname}`, query)) return true;
          }
        }
        return false;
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
        const directCount = (n.files ? n.files.length : 0) + (n.otherFiles ? n.otherFiles.length : 0);
        const badgeCount = hasKids ? kids.length : directCount;
        const indentPx = 8 + Math.min(n.depth - 1, 6) * 14;

        const toggleBtn = el("button", {
          class: `tree-toggle ${hasKids ? (isOpen ? "open" : "") : "leaf"}`,
          type: "button", "aria-label": hasKids ? "Toggle folder" : "",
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
          style: `padding-left:${indentPx}px`,
          onclick: () => selectNode(n.path, hasKids)
        },
          toggleBtn,
          n.depth <= 2
            ? el("span", { class: "dot", style: `background:${colorFor(n.domain)}` })
            : el("span", { class: "folder-icon" }, "\u25B8"),
          el("span", { class: "tree-label", title: `${n.path}/` }, n.name),
          badgeCount > 0 ? el("span", { class: "tree-count" }, String(badgeCount)) : null
        );

        const wrap = el("div", { class: `tree-group depth-${n.depth} ${n.depth >= 4 ? "depth-4plus" : ""}` }, row);
        if (hasKids && isOpen) {
          const childBox = el("div", { class: "tree-children open" });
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
        let ftTotal = 0;
        if (query && query.length >= FT_MIN_LEN) {
          const ft = searchDocContents(query);
          ftTotal = ft.total;
          if (ft.items.length > 0) {
            const label = ft.total > ft.items.length
              ? `Showing ${ft.items.length} of ${ft.total}`
              : `${ft.total} doc${ft.total === 1 ? "" : "s"}`;
            const panel = el("div", { class: "ft-panel" },
              el("div", { class: "ft-head" },
                el("span", {}, "Content matches"),
                el("span", {}, label)
              )
            );
            for (const item of ft.items) {
              const snipEl = el("div", { class: "ft-snip" });
              snipEl.innerHTML = renderSnippetHtml(item.snippet, query);
              const btn = el("button", {
                type: "button",
                class: `ft-item ${activeDocPath === item.path ? "active" : ""}`,
                onclick: () => openDoc(item.path)
              },
                el("div", { class: "ft-path" }, item.path, el("span", { class: "ft-line" }, `:${item.line}`)),
                snipEl
              );
              panel.appendChild(btn);
            }
            treeEl.appendChild(panel);
          }
        }
        for (const d of rootDomains) {
          const node = renderNode(d);
          if (node) { treeEl.appendChild(node); rendered++; }
        }
        if (rendered === 0 && ftTotal === 0) treeEl.appendChild(el("div", { class: "tree-empty" }, "No matching folders, files, or text."));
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

      function openImage(imgPath) {
        activeDocPath = imgPath;
        const parentDir = imgPath.includes("/") ? imgPath.split("/").slice(0, -1).join("/") : "";
        if (parentDir && nodeMap.has(parentDir)) { selectedPath = parentDir; expandAncestors(parentDir); }
        try { history.pushState(null, "", `#img=${encodeURIComponent(imgPath)}`); } catch {}
        renderTree();
        mainEl.innerHTML = "";
        mainEl.scrollTop = 0;
        renderBreadcrumb(imgPath, true);
        const name = imgPath.split("/").pop();
        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" }, name),
            el("div", { class: "detail-path" }, imgPath)
          ),
          el("div", { class: "detail-actions" },
            parentDir && nodeMap.has(parentDir)
              ? el("button", { class: "btn", type: "button", onclick: () => selectNode(parentDir) }, "\u2190 Folder")
              : null,
            el("a", { class: "btn btn-primary", href: encodePath(imgPath), target: "_blank", rel: "noopener" }, "Open file")
          )
        ));
        mainEl.appendChild(el("div", { class: "doc-shell img-shell" },
          el("img", { src: encodePath(imgPath), alt: name })
        ));
      }

      async function openDoc(docPath) {
        activeDocPath = docPath;
        const parentDir = docPath.includes("/") ? docPath.split("/").slice(0, -1).join("/") : "";
        if (parentDir && nodeMap.has(parentDir)) { selectedPath = parentDir; expandAncestors(parentDir); }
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
            } catch (err) { loadError = String(err); }
          } else {
            loadError = `This file is not in the offline bundle (larger than ${DATA.embedMaxKb} KB, archived, or bundle size cap reached). Browser security blocks fetch() on file:// URLs.`;
          }
        }
        renderDoc(docPath, content, loadError);
      }

      const mainEl = document.getElementById("main");

      function renderBreadcrumb(path, isFile = false) {
        const bc = el("div", { class: "breadcrumb" },
          el("button", { type: "button", onclick: () => { renderOverview(); renderTree(); } }, DATA.title)
        );
        const parts = path.split("/");
        let acc = "";
        parts.forEach((p, idx) => {
          acc = acc ? `${acc}/${p}` : p;
          bc.appendChild(el("span", null, "/"));
          if (idx === parts.length - 1 && isFile) bc.appendChild(el("span", { style: "color:var(--text)" }, p));
          else if (idx === parts.length - 1) bc.appendChild(el("span", { style: "color:var(--text)" }, p));
          else if (nodeMap.has(acc)) {
            const target = acc;
            bc.appendChild(el("button", { type: "button", onclick: () => selectNode(target) }, p));
          } else bc.appendChild(el("span", null, p));
        });
        mainEl.appendChild(bc);
      }

      function statusBadge(status) {
        if (!status) return null;
        const cls = status === "active" ? "pill pill-ok" : (status === "paused" ? "pill pill-warn" : "pill");
        return el("span", { class: cls }, status);
      }

      function renderDoc(docPath, rawContent, loadError) {
        mainEl.innerHTML = "";
        mainEl.scrollTop = 0;
        renderBreadcrumb(docPath, true);

        const parentDir = docPath.includes("/") ? docPath.split("/").slice(0, -1).join("/") : "";
        const copyBtn = el("button", {
          class: "btn", type: "button",
          onclick: () => {
            if (navigator.clipboard) {
              navigator.clipboard.writeText(docPath).catch(() => {});
              copyBtn.textContent = "Copied!";
              setTimeout(() => { copyBtn.textContent = "Copy path"; }, 1200);
            }
          }
        }, "Copy path");
        const toggleRawBtn = el("button", {
          class: `btn ${showRaw ? "btn-active" : ""}`, type: "button",
          onclick: () => { showRaw = !showRaw; renderDoc(docPath, rawContent, loadError); }
        }, showRaw ? "Rendered" : "Raw");

        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" }, docPath.split("/").pop()),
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
              " to open it directly, or run ", el("code", null, "python3 -m http.server"),
              " in the vault root to enable dynamic preview for every file."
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
          mdDiv.querySelectorAll("a[data-md-link]").forEach(a => {
            a.addEventListener("click", (e) => { e.preventDefault(); openDoc(a.getAttribute("data-md-link")); });
          });
          mdDiv.querySelectorAll("a[data-img-link]").forEach(a => {
            a.addEventListener("click", (e) => { e.preventDefault(); openImage(a.getAttribute("data-img-link")); });
          });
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
        const connPanel = renderConnectionsPanel(docPath);
        if (connPanel) mainEl.appendChild(connPanel);
      }

      function renderOverview() {
        selectedPath = null;
        activeDocPath = null;
        try { history.replaceState(null, "", location.pathname + location.search); } catch {}
        mainEl.innerHTML = "";
        mainEl.appendChild(el("div", { class: "detail-header" },
          el("div", { class: "detail-title-wrap" },
            el("h2", { class: "detail-title" }, DATA.title),
            el("div", { class: "detail-path" },
              `Full-depth vault explorer · ${DATA.stats.dirs} folders · ${DATA.stats.allFiles} files · ${DATA.stats.embeddedDocs} notes bundled offline`
            )
          )
        ));

        if (DATA.stats.errors > 0) {
          const issueNodes = DATA.nodes.filter(n => n.issues && n.issues.length > 0);
          const list = el("ul");
          for (const n of issueNodes) for (const iss of n.issues) list.appendChild(el("li", null, iss));
          mainEl.appendChild(el("div", { class: "alert-box" },
            el("strong", null, `${DATA.stats.errors} metadata or structure ${DATA.stats.errors === 1 ? "issue" : "issues"} detected (Levels 1–3)`),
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
          const items = countItemsInDomain(d.path);
          const filesTotal = countFilesRec(d.path);
          grid.appendChild(el("button", {
            class: "card", type: "button",
            onclick: () => selectNode(d.path, true)
          },
            el("div", { class: "card-top" },
              el("div", { class: "card-title domain-font" },
                el("span", { class: "dot", style: `background:${colorFor(d.domain)}` }),
                d.name
              ),
              el("span", { class: "pill" }, `${filesTotal} files`)
            ),
            el("div", { class: "card-desc" }, d.desc),
            el("div", { class: "card-meta" },
              el("span", null, `${topics} topics`),
              el("span", null, `${items} items`)
            )
          ));
        }
        mainEl.appendChild(grid);

        mainEl.appendChild(el("div", { class: "footer-note" },
          "Levels 1–3 carry mandatory ", el("code", null, "META.md"), " governance; below Level 3 you can browse every subfolder and file freely. ",
          "Press ", el("code", null, "/"), " to search anywhere in the tree."
        ));
      }

      function renderDetail(n) {
        if (!n) return renderOverview();
        mainEl.innerHTML = "";
        mainEl.scrollTop = 0;
        renderBreadcrumb(n.path, false);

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
            el("div", { class: "detail-path" }, `${n.path}/ · Level ${n.depth}`)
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

        if (n.desc) mainEl.appendChild(el("div", { class: "desc-card" }, n.desc));

        // Subfolders
        const kids = childrenMap.get(n.path) || [];
        if (kids.length > 0) {
          mainEl.appendChild(el("div", { class: "section-title" },
            n.depth === 1 ? `Topics (${kids.length})` : (n.depth === 2 ? `Items (${kids.length})` : `Subfolders (${kids.length})`)
          ));
          const grid = el("div", { class: "cards-grid" });
          for (const k of kids) {
            const subDirs = (childrenMap.get(k.path) || []).length;
            const totalFiles = countFilesRec(k.path);
            grid.appendChild(el("button", {
              class: "card", type: "button",
              onclick: () => selectNode(k.path, true)
            },
              el("div", { class: "card-top" },
                el("div", { class: "card-title" },
                  el("span", { class: "folder-icon" }, "\u25B8"),
                  k.name
                ),
                k.status ? statusBadge(k.status) : el("span", { class: "pill" }, `${totalFiles}`)
              ),
              k.desc ? el("div", { class: "card-desc" }, k.desc) : null,
              el("div", { class: "card-meta" },
                subDirs > 0 ? el("span", null, `${subDirs} subfolders`) : null,
                el("span", null, `${totalFiles} files`)
              )
            ));
          }
          mainEl.appendChild(grid);
        }

        // Markdown files (rendered inside viewer)
        const files = n.files || [];
        if (files.length > 0) {
          mainEl.appendChild(el("div", { class: "section-title" }, `Markdown Notes (${files.length})`));
          const fgrid = el("div", { class: "files-grid" });
          for (const f of files) {
            const docPath = `${n.path}/${f}`;
            fgrid.appendChild(el("button", {
              class: "file-card", type: "button",
              onclick: () => openDoc(docPath)
            },
              el("span", { class: "file-left" },
                el("span", { class: "file-icon" }, "\u25A4"),
                el("span", { class: "file-name", title: f }, f)
              ),
              el("span", { class: "pill pill-ext" }, "md")
            ));
          }
          mainEl.appendChild(fgrid);
        }

        // Non-Markdown files (inline preview for images, direct link for others)
        const others = n.otherFiles || [];
        if (others.length > 0) {
          mainEl.appendChild(el("div", { class: "section-title" }, `Other Files (${others.length})`));
          const ogrid = el("div", { class: "files-grid" });
          for (const f of others) {
            const fullPath = `${n.path}/${f}`;
            const ext = fileExt(f);
            if (IMG_EXT.test(f)) {
              ogrid.appendChild(el("button", {
                class: "file-card", type: "button",
                onclick: () => openImage(fullPath)
              },
                el("span", { class: "file-left" },
                  el("span", { class: "file-icon" }, "\u25A3"),
                  el("span", { class: "file-name", title: f }, f)
                ),
                el("span", { class: "pill pill-ext" }, ext)
              ));
            } else {
              ogrid.appendChild(el("a", {
                class: "file-card", href: encodePath(fullPath), target: "_blank", rel: "noopener"
              },
                el("span", { class: "file-left" },
                  el("span", { class: "file-icon" }, "\u25AB"),
                  el("span", { class: "file-name", title: f }, f)
                ),
                el("span", { class: "pill pill-ext" }, ext)
              ));
            }
          }
          mainEl.appendChild(ogrid);
        }

        if (kids.length === 0 && files.length === 0 && others.length === 0) {
          mainEl.appendChild(el("div", { class: "footer-note" }, "Empty folder."));
        }

        // GitHub-style inline README preview in Level 3+ or external/browse_dirs folder views
        if ((n.depth >= 3 || n.external) && files.length > 0) {
          const readmeName = files.find(f => f.toLowerCase() === "readme.md");
          if (readmeName) {
            const readmePath = `${n.path}/${readmeName}`;
            const sectionTitle = el("div", { class: "section-title", style: "display:flex;align-items:center;justify-content:space-between;gap:8px;" },
              el("span", null, readmeName),
              el("span", { style: "display:flex;gap:6px;" },
                el("button", { class: "btn", style: "padding:3px 9px;font-size:11.5px;text-transform:none;letter-spacing:0;", type: "button", onclick: () => openDoc(readmePath) }, "Full view")
              )
            );
            mainEl.appendChild(sectionTitle);
            const readmeHolder = el("article", { class: "doc-shell" });
            mainEl.appendChild(readmeHolder);

            const renderInlineReadme = (raw) => {
              const { fm, body } = parseFrontmatter(raw);
              if (fm) {
                const fmBox = el("div", { class: "fm-box" });
                for (const [k, v] of fm) {
                  fmBox.appendChild(el("span", { class: "fm-item" },
                    el("span", { class: "fm-key" }, `${k}:`),
                    el("span", { class: "fm-val" }, v)
                  ));
                }
                readmeHolder.appendChild(fmBox);
              }
              const mdDiv = el("div", { class: "md-body" });
              mdDiv.innerHTML = renderMarkdown(body, readmePath);
              mdDiv.querySelectorAll("a[data-md-link]").forEach(a => {
                a.addEventListener("click", (e) => { e.preventDefault(); openDoc(a.getAttribute("data-md-link")); });
              });
              mdDiv.querySelectorAll("a[data-img-link]").forEach(a => {
                a.addEventListener("click", (e) => { e.preventDefault(); openImage(a.getAttribute("data-img-link")); });
              });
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
              readmeHolder.appendChild(mdDiv);
            };

            if (Object.prototype.hasOwnProperty.call(DOCS, readmePath)) {
              renderInlineReadme(DOCS[readmePath]);
              const connPanel = renderConnectionsPanel(readmePath);
              if (connPanel) mainEl.appendChild(connPanel);
            } else if (location.protocol === "http:" || location.protocol === "https:") {
              readmeHolder.appendChild(el("div", { class: "muted", style: "color:var(--muted);font-size:13px;" }, "Loading README..."));
              fetch(encodePath(readmePath))
                .then(r => r.ok ? r.text() : Promise.reject(new Error(`HTTP ${r.status}`)))
                .then(txt => { readmeHolder.innerHTML = ""; if (selectedPath === n.path && !activeDocPath) renderInlineReadme(txt); })
                .catch(() => { readmeHolder.remove(); sectionTitle.remove(); });
            } else {
              readmeHolder.remove();
              sectionTitle.remove();
            }
          }
        }
      }

      // Controls
      const searchEl = document.getElementById("search");
      let searchTimer = null;
      searchEl.addEventListener("input", () => {
        clearTimeout(searchTimer);
        searchTimer = setTimeout(() => {
          query = searchEl.value.trim().toLowerCase();
          renderTree();
        }, 120);
      });
      document.addEventListener("keydown", (e) => {
        if (e.key === "/" && document.activeElement !== searchEl && document.activeElement.tagName !== "INPUT") {
          e.preventDefault(); searchEl.focus();
        } else if (e.key === "Escape" && document.activeElement === searchEl) {
          clearTimeout(searchTimer);
          searchEl.value = ""; query = ""; searchEl.blur(); renderTree();
        }
      });
      document.getElementById("btn-expand").addEventListener("click", () => {
        for (const n of DATA.nodes) expanded.add(n.path);
        renderTree();
      });
      document.getElementById("btn-collapse").addEventListener("click", () => {
        expanded.clear(); renderTree();
      });
      document.getElementById("brand-home").addEventListener("click", () => {
        renderOverview(); renderTree();
      });

      function routeFromHash() {
        const h = location.hash ? location.hash.slice(1) : "";
        if (h.startsWith("doc=")) openDoc(decodeURIComponent(h.slice(4)));
        else if (h.startsWith("img=")) openImage(decodeURIComponent(h.slice(4)));
        else if (h.startsWith("dir=")) {
          const p = decodeURIComponent(h.slice(4));
          if (nodeMap.has(p)) selectNode(p);
          else { renderTree(); renderOverview(); }
        } else if (h && nodeMap.has(decodeURIComponent(h))) selectNode(decodeURIComponent(h));
        else { renderTree(); renderOverview(); }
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

printf 'Indexed %d directories at levels 1-3 (%d total dirs, %d total files, %d errors, %d logs older than %dd, %d notes bundled in memtree-docs.js%s).\n' \
  "$l3_dir_count" "$all_dir_count" "$all_file_count" "$error_count" "$old_log_count" "$COMPACTION_DAYS" "$embedded_count" \
  "$( [[ "$skipped_big_count" -gt 0 ]] && printf ', %d skipped' "$skipped_big_count" || printf '' )"
