#!/usr/bin/env bash
# Deterministic Markdown relative-link checker for memtree.md (pure Bash + POSIX tools, no LLM).
# Scans active *.md files (skipping .git, .worktrees, <ops_dir>/memory/archive, templates, and examples),
# writes link-errors.log with source location, broken target, and optional moved-file hints.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${ROOT_DIR}/.memtree.conf"
ERROR_LOG="${ROOT_DIR}/link-errors.log"
OPS_DIR="tech/ops"
if [[ -f "$CONF_FILE" ]]; then
  while IFS='=' read -r raw_k raw_v || [[ -n "${raw_k:-}" ]]; do
    raw_k="${raw_k%$'\r'}"; raw_v="${raw_v%$'\r'}"
    raw_k="${raw_k#"${raw_k%%[![:space:]]*}"}"; raw_k="${raw_k%"${raw_k##*[![:space:]]}"}"
    raw_v="${raw_v#"${raw_v%%[![:space:]]*}"}"; raw_v="${raw_v%"${raw_v##*[![:space:]]}"}"
    [[ "$raw_k" == "ops_dir" && -n "$raw_v" ]] && OPS_DIR="${raw_v%/}"
  done < "$CONF_FILE"
fi

SCAN_TIMESTAMP="$(date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z)"
INCLUDE_ARCHIVE=0
INCLUDE_TEMPLATES=0

usage() {
  cat <<'EOF'
Usage: ./check-links.sh [--include-archive] [--include-templates]

Checks relative Markdown links across active *.md files and writes link-errors.log.
Exit code: 0 if zero issues found, 1 if broken or non-portable links are detected.
EOF
}

for arg in "$@"; do
  case "$arg" in
    --include-archive) INCLUDE_ARCHIVE=1 ;;
    --include-templates) INCLUDE_TEMPLATES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown argument: %s\n' "$arg" >&2; usage >&2; exit 2 ;;
  esac
done

TMP_ERRORS="$(mktemp)"
TMP_INDEX_LIST="$(mktemp)"
cleanup() {
  rm -f "$TMP_ERRORS" "$TMP_INDEX_LIST"
}
trap cleanup EXIT

# Portable basename -> relative path lookup table (works on Bash 3.2+ and Bash 5)
(
  cd "$ROOT_DIR" && \
  find . \( -name '.git' -o -name '.worktrees' \) -prune -o \( -type f -o -type d \) -print | LC_ALL=C sort
) > "$TMP_INDEX_LIST"

find_prune_expr=( -name '.git' -o -name '.worktrees' )
if [[ "$INCLUDE_ARCHIVE" -eq 0 ]]; then
  find_prune_expr+=( -o -path "./${OPS_DIR}/memory/archive" )
fi
if [[ "$INCLUDE_TEMPLATES" -eq 0 ]]; then
  find_prune_expr+=( -o -name 'templates' -o -name 'examples' )
fi

extract_links() {
  cd "$ROOT_DIR"
  find . \( "${find_prune_expr[@]}" \) -prune -o -type f -name '*.md' -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 awk '
      FNR == 1 { fence = "" }
      /^[[:space:]]*(```|~~~)/ {
        if (match($0, /(```|~~~)/)) {
          mark = substr($0, RSTART, 3)
          if (fence == "") fence = mark
          else if (fence == mark) fence = ""
        }
        next
      }
      fence != "" { next }
      {
        line = $0
        gsub(/`[^`]*`/, "", line)
        while (match(line, /\[[^\]]*\]\((<[^>]+>|[^)[:space:]]+)\)/)) {
          raw = substr(line, RSTART, RLENGTH)
          sub(/^\[[^\]]*\]\(/, "", raw)
          sub(/\)$/, "", raw)
          if (raw ~ /^<.*>$/) {
            raw = substr(raw, 2, length(raw) - 2)
          }
          printf "%s\t%d\t%s\n", FILENAME, FNR, raw
          line = substr(line, RSTART + RLENGTH)
        }
      }
    '
}

url_decode() {
  local s="$1"
  if [[ "$s" == *%* ]]; then
    printf '%b' "${s//%/\\x}"
  else
    printf '%s' "$s"
  fi
}

lookup_hint() {
  local target_path="$1"
  local clean="${target_path%/}"
  local base="${clean##*/}"
  if [[ -z "$base" || "$base" == "." || "$base" == ".." ]]; then
    printf 'none'
    return 0
  fi
  local matches=""
  matches="$(awk -v b="$base" '
    {
      rel = $0; sub(/^\.\//, "", rel)
      if (rel == "" || rel == ".") next
      n = split(rel, parts, "/")
      if (parts[n] == b) {
        c++
        if (c <= 3) out = (out == "" ? rel : out " ; " rel)
      }
    }
    END { print out }
  ' "$TMP_INDEX_LIST")"
  if [[ -n "$matches" ]]; then
    printf 'candidate=%s' "$matches"
  else
    printf 'not_found_in_repo'
  fi
}

file_count=0
checked=0
error_count=0

while IFS= read -r -d '' _; do
  file_count=$((file_count + 1))
done < <(
  cd "$ROOT_DIR" && \
  find . \( "${find_prune_expr[@]}" \) -prune -o -type f -name '*.md' -print0
)

while IFS=$'\t' read -r src line_no target; do
  case "$target" in
    \#*|*\{*\}*|*\<*\>*|http:*|https:*|mailto:*|data:*|tel:*)
      continue ;;
  esac

  if [[ "$target" == file://* ]]; then
    checked=$((checked + 1))
    rel_src="${src#./}"
    if [[ "$target" != file:///* ]]; then
      stripped="${target#file://}"
      src_dir="${src%/*}"
      if [[ -e "${ROOT_DIR}/${src_dir#./}/${stripped}" ]]; then
        hint="drop_file_scheme=${stripped}"
      else
        hint="$(lookup_hint "$stripped")"
      fi
      printf '%s INVALID_FILE_URI %s:%s -> %s (%s)\n' \
        "$SCAN_TIMESTAMP" "$rel_src" "$line_no" "$target" "$hint" >> "$TMP_ERRORS"
    else
      printf '%s NON_PORTABLE_FILE_URI %s:%s -> %s (use relative path)\n' \
        "$SCAN_TIMESTAMP" "$rel_src" "$line_no" "$target" >> "$TMP_ERRORS"
    fi
    error_count=$((error_count + 1))
    continue
  fi

  path="${target%%#*}"
  path="${path%%\?*}"
  [[ -z "$path" ]] && continue

  decoded="$(url_decode "$path")"
  checked=$((checked + 1))
  rel_src="${src#./}"
  src_dir="${rel_src%/*}"
  [[ "$src_dir" == "$rel_src" ]] && src_dir="."

  if [[ "$decoded" == /* ]]; then
    if [[ -e "$decoded" ]]; then
      printf '%s NON_PORTABLE_ABS_PATH %s:%s -> %s (use relative path)\n' \
        "$SCAN_TIMESTAMP" "$rel_src" "$line_no" "$target" >> "$TMP_ERRORS"
    else
      hint="$(lookup_hint "$decoded")"
      printf '%s BROKEN_ABS_LINK %s:%s -> %s (%s)\n' \
        "$SCAN_TIMESTAMP" "$rel_src" "$line_no" "$target" "$hint" >> "$TMP_ERRORS"
    fi
    error_count=$((error_count + 1))
    continue
  fi

  if [[ ! -e "${ROOT_DIR}/${src_dir}/${decoded}" ]]; then
    hint="$(lookup_hint "$decoded")"
    printf '%s BROKEN_LINK %s:%s -> %s (%s)\n' \
      "$SCAN_TIMESTAMP" "$rel_src" "$line_no" "$target" "$hint" >> "$TMP_ERRORS"
    error_count=$((error_count + 1))
  fi
done < <( [[ "$file_count" -gt 0 ]] && extract_links || true )

chmod 644 "$TMP_ERRORS"
mv "$TMP_ERRORS" "$ERROR_LOG"

if [[ "$error_count" -gt 0 ]]; then
  cat "$ERROR_LOG"
fi

printf 'Checked %d links across %d files (%d errors, log: link-errors.log).\n' \
  "$checked" "$file_count" "$error_count"

if [[ "$error_count" -gt 0 ]]; then
  exit 1
fi
exit 0
