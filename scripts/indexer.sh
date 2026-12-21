#!/usr/bin/env bash
# Deterministic 3-level directory indexer for memtree.md (pure Bash, no LLM, no external dependencies).
# Scans <domain>/<topic>/<item>/ (depth 1..3), enforces META.md + zero content files at levels 1-2,
# reads optional status: metadata, generates index.md, index.html, and .index-timestamp,
# logs anomalies to indexer-errors.log, and prints a non-fatal compaction reminder for old daily logs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${ROOT_DIR}/.memtree.conf"
INDEX_FILE="${ROOT_DIR}/index.md"
HTML_INDEX_FILE="${ROOT_DIR}/index.html"
TIMESTAMP_FILE="${ROOT_DIR}/.index-timestamp"
ERROR_LOG="${ROOT_DIR}/indexer-errors.log"

# Defaults (overridable via plain key=value .memtree.conf; never executed as shell code)
VAULT_TITLE="$(basename "$ROOT_DIR")"
OPS_DIR="tech/ops"
EXCLUDE_DIRS=".git,.github,.worktrees"
COMPACTION_DAYS="14"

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
    esac
  done < "$CONF_FILE"
fi

# Cross-platform ISO-8601 timestamp (GNU date and BSD/macOS date)
SCAN_TIMESTAMP="$(date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z)"

TMP_INDEX="$(mktemp)"
TMP_HTML="$(mktemp)"
TMP_HTML_ROWS="$(mktemp)"
TMP_ERRORS="$(mktemp)"
TMP_GROUPS="$(mktemp)"
cleanup() {
  rm -f "$TMP_INDEX" "$TMP_HTML" "$TMP_HTML_ROWS" "$TMP_ERRORS" "$TMP_GROUPS"
}
trap cleanup EXIT

html_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  printf '%s' "$s"
}

url_encode_path() {
  local s="$1"
  s="${s//%/%25}"
  s="${s// /%20}"
  s="${s//#/%23}"
  s="${s//\?/%3F}"
  printf '%s' "$s"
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
  local line=""
  local desc=""
  local started=0
  local in_fm=0
  local line_no=0

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line_no=$((line_no + 1))
    if [[ "$line_no" -eq 1 && "$line" == "---" ]]; then
      in_fm=1
      continue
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
      started=1
      continue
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
    printf '%s' "—"
    return 0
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

format_html_files_cell() {
  local rel_path="$1"
  local total="${#PRIORITIZED_MD_FILES[@]}"
  local idx=0 base="" href="" label="" primary_html="" extra_html=""

  if [[ "$total" -eq 0 ]]; then
    printf '%s' '<span class="muted">—</span>'
    return 0
  fi

  for base in "${PRIORITIZED_MD_FILES[@]}"; do
    href="$(html_escape "$(url_encode_path "${rel_path}/${base}")")"
    label="$(html_escape "$base")"
    if [[ "$idx" -lt 4 ]]; then
      primary_html="${primary_html}<a class=\"file-pill\" href=\"${href}\">${label}</a>"
    else
      extra_html="${extra_html}<a class=\"file-pill\" href=\"${href}\">${label}</a>"
    fi
    idx=$((idx + 1))
  done

  if [[ -n "$extra_html" ]]; then
    printf '%s<details class="more-files"><summary>+%d more</summary><div class="more-list">%s</div></details>' \
      "$primary_html" "$((total - 4))" "$extra_html"
  else
    printf '%s' "$primary_html"
  fi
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
  meta_path="${ROOT_DIR}/${rel_path}/META.md"
  meta_missing=0
  meta_status=""

  # Enforce metadata-only Levels 1 and 2 (only META.md, index.md, INDEX.md allowed)
  if [[ "$depth" -eq 1 || "$depth" -eq 2 ]]; then
    while IFS= read -r stray; do
      stray_base="${stray##*/}"
      case "$stray_base" in
        META.md|index.md|INDEX.md) ;;
        *)
          printf '%s CONTENT_AT_LEVEL_%d %s/%s\n' "$SCAN_TIMESTAMP" "$depth" "$rel_path" "$stray_base" >> "$TMP_ERRORS"
          error_count=$((error_count + 1))
          ;;
      esac
    done < <(find "${ROOT_DIR}/${rel_path}" -maxdepth 1 -type f | LC_ALL=C sort)
  fi

  if [[ -f "$meta_path" ]]; then
    desc="$(extract_meta_description "$meta_path")"
    meta_status="$(extract_meta_status "$meta_path")"
    if [[ -z "${desc//[[:space:]]/}" ]]; then
      desc="${dir_name} _(empty META.md)_"
      printf '%s EMPTY_META %s\n' "$SCAN_TIMESTAMP" "$rel_path" >> "$TMP_ERRORS"
      error_count=$((error_count + 1))
      meta_missing=1
    fi
  else
    desc="${dir_name} _(missing META.md)_"
    printf '%s MISSING_META %s\n' "$SCAN_TIMESTAMP" "$rel_path" >> "$TMP_ERRORS"
    error_count=$((error_count + 1))
    meta_missing=1
  fi

  status_md="—"
  status_html='<span class="muted">—</span>'
  if [[ -n "$meta_status" ]]; then
    status_md="\`${meta_status}\`"
    status_html="<span class=\"badge\">$(html_escape "$meta_status")</span>"
  elif [[ "$depth" -eq 3 ]]; then
    status_md="\`active\`"
    status_html='<span class="badge badge-ok">active</span>'
  fi

  collect_prioritized_markdown_files "$rel_path"
  md_count=$((md_count + ${#PRIORITIZED_MD_FILES[@]}))

  key_files="$(format_markdown_files_cell "$rel_path")"
  desc_md="${desc//|/\\|}"
  key_files="${key_files//|/\\|}"
  printf '| [`%s/`](%s/) | %s | %s | %s |\n' "$rel_path" "$rel_path" "$status_md" "$desc_md" "$key_files" >> "$TMP_INDEX"

  top_group="${rel_path%%/*}"
  printf '%s\n' "$top_group" >> "$TMP_GROUPS"

  rel_href="$(html_escape "$(url_encode_path "${rel_path}/")")"
  rel_html="$(html_escape "${rel_path}/")"
  desc_html="$(html_escape "$desc")"
  files_html="$(format_html_files_cell "$rel_path")"
  search_blob="$(html_escape "${rel_path} ${meta_status} ${desc} ${PRIORITIZED_MD_FILES[*]:-}")"
  row_class=""
  [[ "$meta_missing" -eq 1 ]] && row_class=" has-error"

  printf '<tr class="dir-row%s" data-group="%s" data-search="%s"><td class="col-dir"><a class="dir-link" href="%s"><code>%s</code></a></td><td>%s</td><td class="col-desc">%s</td><td class="col-files">%s</td></tr>\n' \
    "$row_class" "$(html_escape "$top_group")" "$search_blob" "$rel_href" "$rel_html" "$status_html" "$desc_html" "$files_html" >> "$TMP_HTML_ROWS"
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

# Build dynamic domain filter buttons from discovered top-level domains
FILTER_BUTTONS_HTML='<button class="filter-btn active" data-group="ALL">All</button>'
if [[ -s "$TMP_GROUPS" ]]; then
  while IFS= read -r grp; do
    [[ -z "$grp" ]] && continue
    grp_esc="$(html_escape "$grp")"
    FILTER_BUTTONS_HTML="${FILTER_BUTTONS_HTML}"$'\n'"        <button class=\"filter-btn\" data-group=\"${grp_esc}\">${grp_esc}</button>"
  done < <(LC_ALL=C sort -u "$TMP_GROUPS")
fi

# Build quick nav links (only include files that exist)
QUICK_NAV_HTML=""
for qlink in "AGENTS.md" "${OPS_DIR}/memory/STATE.md" "${OPS_DIR}/memory/SUMMARY.md" "${OPS_DIR}/rules/golden-rules.md" "index.md" "graph.html" "link-errors.log"; do
  if [[ -f "${ROOT_DIR}/${qlink}" || "$qlink" == "index.md" ]]; then
    q_esc="$(html_escape "$qlink")"
    q_label="$(basename "$qlink")"
    [[ "$qlink" == "AGENTS.md" ]] && q_label="AGENTS.md"
    QUICK_NAV_HTML="${QUICK_NAV_HTML}      <a class=\"quick-link\" href=\"${q_esc}\">$(html_escape "$q_label")</a>"$'\n'
  fi
done

root_md_count="$(find "$ROOT_DIR" -maxdepth 1 -type f -name '*.md' | wc -l | tr -d '[:space:]')"
total_md_count=$((md_count + root_md_count))
vault_title_html="$(html_escape "$VAULT_TITLE")"

{
  cat <<HTML_HEAD
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${vault_title_html} — memtree.md Index</title>
  <style>
    :root {
      --bg: #f7f8fa; --surface: #ffffff; --surface-alt: #f1f4f8; --border: #dfe4ec;
      --text: #161b22; --muted: #5c6675; --accent: #0969da; --accent-soft: #e8f1fc;
      --ok: #1a7f37; --ok-soft: #dafbe1; --err: #cf222e; --err-soft: #ffebe9; --radius: 10px;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0d1117; --surface: #161b22; --surface-alt: #1f2630; --border: #30363d;
        --text: #e6edf3; --muted: #8b949e; --accent: #58a6ff; --accent-soft: #16263a;
        --ok: #3fb950; --ok-soft: #132d1c; --err: #f85149; --err-soft: #38181a;
      }
    }
    * { box-sizing: border-box; }
    body { margin: 0; padding: 24px 20px 48px; background: var(--bg); color: var(--text); font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; line-height: 1.5; }
    .container { max-width: 1320px; margin: 0 auto; }
    header { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: flex-end; gap: 16px; margin-bottom: 18px; }
    h1 { margin: 0; font-size: 1.6rem; letter-spacing: -0.02em; }
    .subtitle { margin: 4px 0 0; color: var(--muted); font-size: 0.92rem; }
    .stats { display: flex; flex-wrap: wrap; gap: 8px; }
    .badge { display: inline-flex; align-items: center; gap: 6px; padding: 5px 10px; border-radius: 999px; font-size: 0.82rem; font-weight: 600; background: var(--surface); border: 1px solid var(--border); }
    .badge-ok { background: var(--ok-soft); color: var(--ok); border-color: transparent; }
    .badge-err { background: var(--err-soft); color: var(--err); border-color: transparent; }
    .quick-nav { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 16px; }
    .quick-link { text-decoration: none; color: var(--accent); background: var(--surface); border: 1px solid var(--border); border-radius: 8px; padding: 5px 11px; font-size: 0.84rem; font-weight: 500; }
    .quick-link:hover { border-color: var(--accent); background: var(--accent-soft); }
    .toolbar { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; margin-bottom: 14px; }
    .search-box { flex: 1 1 280px; padding: 9px 13px; border-radius: 8px; border: 1px solid var(--border); background: var(--surface); color: var(--text); font-size: 0.94rem; outline: none; }
    .search-box:focus { border-color: var(--accent); box-shadow: 0 0 0 3px var(--accent-soft); }
    .filters { display: flex; flex-wrap: wrap; gap: 6px; }
    .filter-btn { cursor: pointer; border: 1px solid var(--border); background: var(--surface); color: var(--text); border-radius: 8px; padding: 6px 12px; font-size: 0.84rem; font-weight: 500; }
    .filter-btn.active { background: var(--accent); color: #ffffff; border-color: var(--accent); }
    .count-label { color: var(--muted); font-size: 0.85rem; margin-left: auto; }
    .table-wrap { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow-x: auto; }
    table { width: 100%; border-collapse: collapse; text-align: left; font-size: 0.9rem; }
    thead th { background: var(--surface-alt); padding: 11px 14px; font-size: 0.8rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); border-bottom: 1px solid var(--border); }
    tbody td { padding: 10px 14px; border-bottom: 1px solid var(--border); vertical-align: top; }
    tbody tr:last-child td { border-bottom: none; }
    tbody tr:hover { background: var(--surface-alt); }
    tr.has-error { background: var(--err-soft); }
    .col-dir { white-space: nowrap; width: 24%; }
    .col-desc { width: 42%; }
    .col-files { width: 34%; }
    .dir-link { color: var(--accent); text-decoration: none; font-weight: 600; }
    .dir-link:hover { text-decoration: underline; }
    code { font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; font-size: 0.84rem; }
    .file-pill { display: inline-block; margin: 2px 5px 2px 0; padding: 2px 8px; border-radius: 6px; background: var(--accent-soft); color: var(--accent); text-decoration: none; font-size: 0.8rem; font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; }
    .file-pill:hover { text-decoration: underline; }
    .more-files { margin-top: 4px; }
    .more-files summary { cursor: pointer; color: var(--muted); font-size: 0.8rem; user-select: none; }
    .more-list { margin-top: 4px; }
    .muted { color: var(--muted); }
    .hidden { display: none; }
  </style>
</head>
<body>
  <div class="container">
    <header>
      <div>
        <h1>${vault_title_html} — Global Directory Index</h1>
        <p class="subtitle">Generated by <code>./indexer.sh</code> (<code>memtree.md</code>) &middot; Scanned: <code>$(html_escape "$SCAN_TIMESTAMP")</code></p>
      </div>
      <div class="stats">
        <span class="badge">${dir_count} directories</span>
        <span class="badge">${total_md_count} Markdown files</span>
        <span class="badge $( [[ "$error_count" -eq 0 ]] && printf 'badge-ok' || printf 'badge-err' )">${error_count} anomalies</span>
      </div>
    </header>
    <nav class="quick-nav" aria-label="Quick links">
${QUICK_NAV_HTML}    </nav>
    <div class="toolbar">
      <input id="search" class="search-box" type="search" placeholder="Search folder, status, description, or file..." autocomplete="off">
      <div class="filters" role="group" aria-label="Filter by domain">
        ${FILTER_BUTTONS_HTML}
      </div>
      <span id="visible-count" class="count-label">${dir_count} visible</span>
    </div>
    <div class="table-wrap">
      <table>
        <thead>
          <tr><th>Directory</th><th>Status</th><th>Description</th><th>Markdown Files</th></tr>
        </thead>
        <tbody id="dir-tbody">
HTML_HEAD
  cat "$TMP_HTML_ROWS"
  cat <<'HTML_TAIL'
        </tbody>
      </table>
    </div>
  </div>
  <script>
    (function () {
      const searchEl = document.getElementById("search");
      const countEl = document.getElementById("visible-count");
      const rows = Array.from(document.querySelectorAll("#dir-tbody tr"));
      const buttons = Array.from(document.querySelectorAll(".filter-btn"));
      let activeGroup = "ALL";
      function applyFilter() {
        const q = searchEl.value.trim().toLowerCase();
        let shown = 0;
        for (const row of rows) {
          const group = row.dataset.group || "";
          const haystack = (row.dataset.search || "").toLowerCase();
          const groupMatch = activeGroup === "ALL" || group === activeGroup;
          const textMatch = !q || haystack.includes(q);
          const visible = groupMatch && textMatch;
          row.classList.toggle("hidden", !visible);
          if (visible) shown++;
        }
        countEl.textContent = shown + " visible";
      }
      searchEl.addEventListener("input", applyFilter);
      for (const btn of buttons) {
        btn.addEventListener("click", function () {
          activeGroup = btn.dataset.group;
          for (const b of buttons) b.classList.toggle("active", b === btn);
          applyFilter();
        });
      }
    })();
  </script>
</body>
</html>
HTML_TAIL
} > "$TMP_HTML"

chmod 644 "$TMP_INDEX" "$TMP_HTML" "$TMP_ERRORS"
mv "$TMP_INDEX" "$INDEX_FILE"
mv "$TMP_HTML" "$HTML_INDEX_FILE"
mv "$TMP_ERRORS" "$ERROR_LOG"
printf '%s\n' "$SCAN_TIMESTAMP" > "$TIMESTAMP_FILE"

printf 'Indexed %d directories at levels 1-3 (%d errors, %d logs older than %dd).\n' \
  "$dir_count" "$error_count" "$old_log_count" "$COMPACTION_DAYS"
