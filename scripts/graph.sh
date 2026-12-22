#!/usr/bin/env bash
# Deterministic lightweight Markdown knowledge-graph generator for memtree.md (Bash + awk, no Python).
# Scans active *.md files, extracts titles and relative .md-to-.md links, computes node groups,
# degrees, and backlinks, and writes a self-contained graph.html without embedding full note bodies.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${ROOT_DIR}/.memtree.conf"
VAULT_TITLE="$(basename "$ROOT_DIR")"
OPS_DIR="tech/ops"
if [[ -f "$CONF_FILE" ]]; then
  while IFS='=' read -r raw_k raw_v || [[ -n "${raw_k:-}" ]]; do
    raw_k="${raw_k%$'\r'}"; raw_v="${raw_v%$'\r'}"
    raw_k="${raw_k#"${raw_k%%[![:space:]]*}"}"; raw_k="${raw_k%"${raw_k##*[![:space:]]}"}"
    raw_v="${raw_v#"${raw_v%%[![:space:]]*}"}"; raw_v="${raw_v%"${raw_v##*[![:space:]]}"}"
    case "$raw_k" in
      vault_title) [[ -n "$raw_v" ]] && VAULT_TITLE="$raw_v" ;;
      ops_dir) [[ -n "$raw_v" ]] && OPS_DIR="${raw_v%/}" ;;
    esac
  done < "$CONF_FILE"
fi
OUT_FILE="${ROOT_DIR}/graph.html"
SCAN_TIMESTAMP="$(date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z)"

INCLUDE_ARCHIVE=0
INCLUDE_CATALOGS=0

usage() {
  cat <<'EOF'
Usage: ./graph.sh [--include-archive] [--include-catalogs] [-o FILE]

Builds a lightweight interactive graph.html from active Markdown links in a memtree.md vault.
By default excludes <ops_dir>/memory/archive, templates, examples, and hub catalog files
(AGENTS.md, index.md, META.md) so content links stand out cleanly.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --include-archive) INCLUDE_ARCHIVE=1; shift ;;
    --include-catalogs) INCLUDE_CATALOGS=1; shift ;;
    -o|--output)
      [[ $# -lt 2 ]] && { usage >&2; exit 2; }
      OUT_FILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

TMP_HTML="$(mktemp)"
TMP_SCAN="$(mktemp)"
cleanup() {
  rm -f "$TMP_HTML" "$TMP_SCAN"
}
trap cleanup EXIT

find_prune_expr=( -name '.git' -o -name '.worktrees' )
if [[ "$INCLUDE_ARCHIVE" -eq 0 ]]; then
  find_prune_expr+=( -o -path "./${OPS_DIR}/memory/archive" )
fi
find_prune_expr+=( -o -name 'templates' -o -name 'examples' )

is_catalog_file() {
  local rel="$1"
  local base="${rel##*/}"
  case "$base" in
    META.md|AGENTS.md|CLAUDE.md|GEMINI.md|index.md|_index.md) return 0 ;;
  esac
  case "$rel" in
    */INDEX.md) return 0 ;;
  esac
  return 1
}

classify_group_into() {
  local rel="$1"
  local rest=""
  if [[ "$rel" == "${OPS_DIR}/memory/"* ]]; then
    NODE_GRP='memory'
  elif [[ "$rel" == "${OPS_DIR}/rules/"* ]]; then
    NODE_GRP='rules'
  elif [[ "$rel" == */tools/skills/* ]]; then
    NODE_GRP='skills'
  elif [[ "$rel" == */*/* ]]; then
    # Group by Level-2 topic under tech/ (projects, docs, tools, ...); keep other domains clean
    local top="${rel%%/*}"
    if [[ "$top" == "tech" ]]; then
      rest="${rel#*/}"
      NODE_GRP="${rest%%/*}"
    else
      NODE_GRP="$top"
    fi
  elif [[ "$rel" == */* ]]; then
    NODE_GRP="${rel%%/*}"
  else
    NODE_GRP='root'
  fi
}

json_escape_into() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/}"
  s="${s//$'\n'/\\n}"
  # Prevent embedded JSON from closing a <script> tag prematurely.
  s="${s//<\//<\\/}"
  JSON_ESC="$s"
}

url_encode_into() {
  local s="$1"
  s="${s//%/%25}"
  s="${s// /%20}"
  s="${s//#/%23}"
  s="${s//\?/%3F}"
  URL_ENC="$s"
}

url_decode_into() {
  local s="$1"
  if [[ "$s" == *%* ]]; then
    printf -v URL_DEC '%b' "${s//%/\\x}"
  else
    URL_DEC="$s"
  fi
}

# Normalize a relative path against a source directory (relative to repo root) without subshells.
normalize_rel_into() {
  local base_dir="$1"
  local rel_target="$2"
  local combined=""
  local part=""
  local -a parts=()
  local -a stack=()

  if [[ "$base_dir" == "." || -z "$base_dir" ]]; then
    combined="$rel_target"
  else
    combined="${base_dir}/${rel_target}"
  fi

  IFS='/' read -ra parts <<< "$combined"
  for part in "${parts[@]}"; do
    case "$part" in
      ""|".") continue ;;
      "..")
        if [[ "${#stack[@]}" -eq 0 ]]; then
          return 1
        fi
        unset 'stack[${#stack[@]}-1]'
        ;;
      *)
        stack+=("$part")
        ;;
    esac
  done

  if [[ "${#stack[@]}" -eq 0 ]]; then
    return 1
  fi

  local IFS='/'
  NORM_PATH="${stack[*]}"
}

# Single-pass awk extraction: emits N\t<rel_path>\t<title> and L\t<rel_path>\t<raw_target>
(
  cd "$ROOT_DIR"
  find . \( "${find_prune_expr[@]}" \) -prune -o -type f -name '*.md' -print0 \
    | LC_ALL=C sort -z \
    | xargs -0 -r awk '
      function flush_node() {
        if (cur_file != "") {
          printf "N\t%s\t%s\n", cur_file, cur_title
        }
      }
      FNR == 1 {
        flush_node()
        cur_file = FILENAME
        sub(/^\.\//, "", cur_file)
        cur_title = ""
        fence = ""
        in_fm = 0
        fm_done = 0
      }
      FNR == 1 && /^---[[:space:]]*$/ {
        in_fm = 1
        next
      }
      in_fm {
        if (/^---[[:space:]]*$/) {
          in_fm = 0
          fm_done = 1
        }
        next
      }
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
        if (cur_title == "" && $0 ~ /^#[[:space:]]+/) {
          cur_title = $0
          sub(/^#[[:space:]]+/, "", cur_title)
          gsub(/[[:space:]]+$/, "", cur_title)
        }
        line = $0
        gsub(/`[^`]*`/, "", line)
        while (match(line, /\[[^\]]*\]\((<[^>]+>|[^)[:space:]]+)\)/)) {
          raw = substr(line, RSTART, RLENGTH)
          sub(/^\[[^\]]*\]\(/, "", raw)
          sub(/\)$/, "", raw)
          if (raw ~ /^<.*>$/) {
            raw = substr(raw, 2, length(raw) - 2)
          }
          printf "L\t%s\t%s\n", cur_file, raw
          line = substr(line, RSTART + RLENGTH)
        }
      }
      END {
        flush_node()
      }
    '
) > "$TMP_SCAN"

declare -A NODE_TITLE=()
declare -A NODE_GROUP=()
declare -A NODE_DEGREE=()
declare -a NODE_LIST=()
declare -a RAW_LINKS=()

while IFS=$'\t' read -r kind col1 col2; do
  if [[ "$kind" == "N" ]]; then
    rel="$col1"
    title="$col2"
    if [[ "$INCLUDE_CATALOGS" -eq 0 ]] && is_catalog_file "$rel"; then
      continue
    fi
    if [[ -z "$title" ]]; then
      base="${rel##*/}"
      title="${base%.md}"
    fi
    NODE_TITLE["$rel"]="$title"
    classify_group_into "$rel"
    NODE_GROUP["$rel"]="$NODE_GRP"
    NODE_DEGREE["$rel"]=0
    NODE_LIST+=("$rel")
  elif [[ "$kind" == "L" ]]; then
    RAW_LINKS+=("${col1}"$'\t'"${col2}")
  fi
done < "$TMP_SCAN"

declare -A EDGE_SEEN=()
declare -a EDGES=()

for entry in "${RAW_LINKS[@]}"; do
  src="${entry%%$'\t'*}"
  raw="${entry#*$'\t'}"

  [[ -z "${NODE_TITLE[$src]+x}" ]] && continue

  case "$raw" in
    \#*|*\{*\}*|*\<*\>*|http:*|https:*|mailto:*|data:*|tel:*|file:*) continue ;;
  esac

  target="${raw%%#*}"
  target="${target%%\?*}"
  [[ -z "$target" || "$target" == /* ]] && continue
  url_decode_into "$target"
  decoded="$URL_DEC"
  [[ "$decoded" != *.md ]] && continue

  src_dir="${src%/*}"
  [[ "$src_dir" == "$src" ]] && src_dir="."
  if ! normalize_rel_into "$src_dir" "$decoded"; then
    continue
  fi
  dst="$NORM_PATH"
  [[ "$src" == "$dst" ]] && continue
  [[ -z "${NODE_TITLE[$dst]+x}" ]] && continue

  edge_key="${src}__${dst}"
  if [[ -z "${EDGE_SEEN[$edge_key]+x}" ]]; then
    EDGE_SEEN["$edge_key"]=1
    EDGES+=("${src}"$'\t'"${dst}")
    NODE_DEGREE["$src"]=$(( ${NODE_DEGREE["$src"]} + 1 ))
    NODE_DEGREE["$dst"]=$(( ${NODE_DEGREE["$dst"]} + 1 ))
  fi
done

max_degree=1
top_node=""
top_degree=-1
for rel in "${NODE_LIST[@]}"; do
  deg="${NODE_DEGREE[$rel]}"
  if [[ "$deg" -gt "$max_degree" ]]; then
    max_degree="$deg"
  fi
  if [[ "$deg" -gt "$top_degree" ]]; then
    top_degree="$deg"
    top_node="$rel"
  fi
done

# Build compact JSON payload
nodes_json="["
first_n=1
for rel in "${NODE_LIST[@]}"; do
  deg="${NODE_DEGREE[$rel]}"
  # Scale node size cleanly from 14px to 40px using integer math
  size=$(( 14 + (26 * deg) / max_degree ))
  url_encode_into "$rel"; href="$URL_ENC"
  json_escape_into "$rel"; j_id="$JSON_ESC"
  json_escape_into "${NODE_TITLE[$rel]}"; j_label="$JSON_ESC"
  json_escape_into "${NODE_GROUP[$rel]}"; j_group="$JSON_ESC"
  json_escape_into "$href"; j_href="$JSON_ESC"

  [[ "$first_n" -eq 0 ]] && nodes_json+=","
  first_n=0
  nodes_json+="{\"data\":{\"id\":\"${j_id}\",\"label\":\"${j_label}\",\"group\":\"${j_group}\",\"degree\":${deg},\"size\":${size},\"href\":\"${j_href}\"}}"
done
nodes_json+="]"

edges_json="["
first_e=1
for e in "${EDGES[@]}"; do
  src="${e%%$'\t'*}"
  dst="${e#*$'\t'}"
  json_escape_into "$src"; j_src="$JSON_ESC"
  json_escape_into "$dst"; j_dst="$JSON_ESC"
  json_escape_into "${src} -> ${dst}"; j_eid="$JSON_ESC"

  [[ "$first_e" -eq 0 ]] && edges_json+=","
  first_e=0
  edges_json+="{\"data\":{\"id\":\"${j_eid}\",\"source\":\"${j_src}\",\"target\":\"${j_dst}\"}}"
done
edges_json+="]"

json_escape_into "$SCAN_TIMESTAMP"; j_ts="$JSON_ESC"
json_escape_into "$top_node"; j_root="$JSON_ESC"
graph_json="{\"generatedAt\":\"${j_ts}\",\"root\":\"${j_root}\",\"nodes\":${nodes_json},\"edges\":${edges_json}}"

{
  cat <<'HTML_HEAD'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>memtree.md — Knowledge Graph</title>
  <script src="https://cdn.jsdelivr.net/npm/cytoscape@3.28.1/dist/cytoscape.min.js"></script>
  <style>
    :root {
      --bg: #f7f8fa;
      --surface: #ffffff;
      --surface-alt: #f1f4f8;
      --border: #dfe4ec;
      --text: #161b22;
      --muted: #5c6675;
      --accent: #0969da;
      --accent-soft: #e8f1fc;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0d1117;
        --surface: #161b22;
        --surface-alt: #1f2630;
        --border: #30363d;
        --text: #e6edf3;
        --muted: #8b949e;
        --accent: #58a6ff;
        --accent-soft: #16263a;
      }
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      height: 100vh;
      display: flex;
      flex-direction: column;
      background: var(--bg);
      color: var(--text);
      font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      font-size: 14px;
    }
    header {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      padding: 10px 16px;
      background: var(--surface);
      border-bottom: 1px solid var(--border);
      flex-shrink: 0;
    }
    .title-area { display: flex; align-items: baseline; gap: 10px; flex-wrap: wrap; }
    .title-area strong { font-size: 1.05rem; }
    .muted { color: var(--muted); font-size: 0.84rem; }
    .controls { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
    .controls input, .controls select, .controls button {
      font-size: 0.86rem;
      padding: 6px 9px;
      border: 1px solid var(--border);
      border-radius: 7px;
      background: var(--surface);
      color: var(--text);
    }
    .controls input { width: 220px; }
    .controls button { cursor: pointer; }
    .controls button:hover { border-color: var(--accent); background: var(--accent-soft); }
    .toggle {
      display: inline-flex;
      align-items: center;
      gap: 5px;
      font-size: 0.84rem;
      color: var(--muted);
      cursor: pointer;
      user-select: none;
    }
    .legend {
      display: flex;
      flex-wrap: wrap;
      gap: 8px;
      padding: 7px 16px;
      background: var(--surface-alt);
      border-bottom: 1px solid var(--border);
      font-size: 0.8rem;
      align-items: center;
      flex-shrink: 0;
    }
    .legend-item {
      display: inline-flex;
      align-items: center;
      gap: 5px;
      cursor: pointer;
      padding: 2px 7px;
      border-radius: 999px;
      border: 1px solid transparent;
    }
    .legend-item:hover { border-color: var(--border); background: var(--surface); }
    .legend-item.active { border-color: var(--accent); background: var(--accent-soft); font-weight: 600; }
    .dot { width: 10px; height: 10px; border-radius: 50%; display: inline-block; }
    main { display: flex; flex: 1; min-height: 0; overflow: hidden; }
    #graph { flex: 1 1 auto; min-width: 0; background: var(--surface); position: relative; }
    #offline-msg {
      display: none;
      padding: 28px;
      color: var(--muted);
      font-size: 0.92rem;
    }
    #detail {
      flex: 0 0 320px;
      width: 320px;
      min-width: 260px;
      overflow-y: auto;
      overflow-wrap: anywhere;
      padding: 18px 20px;
      background: var(--surface);
      border-left: 1px solid var(--border);
    }
    .chip {
      display: inline-block;
      padding: 2px 9px;
      border-radius: 999px;
      font-size: 0.74rem;
      font-weight: 700;
      color: #fff;
      text-transform: uppercase;
      letter-spacing: 0.04em;
    }
    #detail h2 { margin: 8px 0 4px; font-size: 1.15rem; }
    .path-code {
      display: block;
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
      font-size: 0.8rem;
      color: var(--muted);
      word-break: break-all;
      margin-bottom: 12px;
    }
    .open-btn {
      display: inline-block;
      padding: 6px 12px;
      border-radius: 7px;
      background: var(--accent);
      color: #fff;
      text-decoration: none;
      font-weight: 600;
      font-size: 0.84rem;
      margin-bottom: 16px;
    }
    .open-btn:hover { opacity: 0.9; }
    .conn-section { margin-top: 16px; }
    .conn-section h3 {
      margin: 0 0 6px;
      font-size: 0.84rem;
      text-transform: uppercase;
      letter-spacing: 0.04em;
      color: var(--muted);
    }
    .conn-list { list-style: none; padding: 0; margin: 0; }
    .conn-list li { margin: 4px 0; }
    .conn-link {
      color: var(--accent);
      cursor: pointer;
      text-decoration: none;
      font-size: 0.88rem;
    }
    .conn-link:hover { text-decoration: underline; }
    @media (max-width: 860px) {
      main { flex-direction: column; }
      #graph { flex: 1 1 55%; }
      #detail { flex: 1 1 45%; max-width: none; border-left: none; border-top: 1px solid var(--border); }
    }
  </style>
</head>
<body>
  <header>
    <div class="title-area">
      <strong id="graph-title">memtree.md &mdash; Knowledge Graph</strong>
      <span class="muted" id="stats-label"></span>
      <a class="muted" href="index.html" style="text-decoration:underline;">HTML Index</a>
    </div>
    <div class="controls">
      <input id="search" type="search" placeholder="Search title or path...">
      <select id="filter-group">
        <option value="">All areas</option>
      </select>
      <label class="toggle"><input id="hide-isolated" type="checkbox" checked> Connected only</label>
      <label class="toggle"><input id="show-skills" type="checkbox"> Show skills</label>
      <select id="layout">
        <option value="cose">cose (force)</option>
        <option value="concentric">concentric</option>
        <option value="breadthfirst">breadth-first</option>
        <option value="circle">circle</option>
        <option value="grid">grid</option>
      </select>
      <button id="reset">Reset</button>
    </div>
  </header>
  <div class="legend" id="legend"></div>
  <main>
    <section id="graph">
      <div id="offline-msg">
        Could not load Cytoscape.js from CDN (offline?). You can still browse the full index at <a href="index.html">index.html</a>.
      </div>
    </section>
    <aside id="detail">
      <div id="detail-empty" class="muted">Click any node to inspect connections, backlinks, and open the file.</div>
      <div id="detail-content" hidden>
        <span class="chip" id="detail-group"></span>
        <h2 id="detail-title"></h2>
        <code class="path-code" id="detail-id"></code>
        <div style="display:flex;flex-wrap:wrap;gap:6px;margin-bottom:10px;">
          <a id="detail-index" class="open-btn" style="margin:0;" href="index.html">Open in Index</a>
          <a id="detail-folder" class="open-btn" style="margin:0;background:transparent;color:var(--text);border:1px solid var(--border);" href="index.html">Folder</a>
          <a id="detail-open" class="open-btn" style="margin:0;background:transparent;color:var(--muted);border:1px solid var(--border);" href="#" target="_blank" rel="noopener">Raw .md</a>
        </div>
        <div class="muted" id="detail-degree"></div>
        <div class="conn-section" id="out-section" hidden>
          <h3>Links to (<span id="out-count">0</span>)</h3>
          <ul class="conn-list" id="out-list"></ul>
        </div>
        <div class="conn-section" id="in-section" hidden>
          <h3>Backlinks (<span id="in-count">0</span>)</h3>
          <ul class="conn-list" id="in-list"></ul>
        </div>
      </div>
    </aside>
  </main>
  <script>
HTML_HEAD
  json_escape_into "$VAULT_TITLE"
  printf '    window.GRAPH_DATA = %s;\n' "$graph_json"
  printf '    window.GRAPH_TITLE = "%s";\n' "$JSON_ESC"
  cat <<'HTML_TAIL'
  </script>
  <script>
    (function () {
      const data = window.GRAPH_DATA;
      if (window.GRAPH_TITLE) {
        const titleText = window.GRAPH_TITLE + " \u2014 Knowledge Graph";
        document.title = titleText;
        const titleEl = document.getElementById("graph-title");
        if (titleEl) titleEl.textContent = titleText;
      }
      const GROUP_COLORS = {
        life: "#d97706",
        work: "#0891b2",
        learning: "#a855f7",
        backlog: "#f43f5e",
        projects: "#2563eb",
        docs: "#7c3aed",
        memory: "#16a34a",
        rules: "#dc2626",
        skills: "#14b8a6",
        tools: "#4f46e5",
        root: "#64748b"
      };
      const PALETTE = ["#2563eb", "#0891b2", "#d97706", "#7c3aed", "#16a34a", "#0d9488", "#db2777", "#4f46e5"];
      function colorFor(group) {
        if (GROUP_COLORS[group]) return GROUP_COLORS[group];
        let h = 0;
        for (let i = 0; i < group.length; i++) h = ((h << 5) - h + group.charCodeAt(i)) | 0;
        const c = PALETTE[Math.abs(h) % PALETTE.length];
        GROUP_COLORS[group] = c;
        return c;
      }

      const nodeMap = {};
      const outEdges = {};
      const inEdges = {};
      const groupCounts = {};

      for (const n of data.nodes) {
        n.data.color = colorFor(n.data.group);
        const rawLabel = n.data.label || n.data.id.split("/").pop();
        n.data.shortLabel = rawLabel.length > 22 ? rawLabel.slice(0, 21) + "\u2026" : rawLabel;
        nodeMap[n.data.id] = n.data;
        outEdges[n.data.id] = [];
        inEdges[n.data.id] = [];
        groupCounts[n.data.group] = (groupCounts[n.data.group] || 0) + 1;
      }
      for (const e of data.edges) {
        const { source, target } = e.data;
        if (outEdges[source]) outEdges[source].push(target);
        if (inEdges[target]) inEdges[target].push(source);
      }

      document.getElementById("stats-label").textContent =
        `${data.nodes.length} files \u00b7 ${data.edges.length} links \u00b7 ${data.generatedAt}`;

      const filterSelect = document.getElementById("filter-group");
      const legendEl = document.getElementById("legend");
      const groups = Object.keys(groupCounts).sort((a, b) => groupCounts[b] - groupCounts[a]);

      for (const g of groups) {
        const opt = document.createElement("option");
        opt.value = g;
        opt.textContent = `${g} (${groupCounts[g]})`;
        filterSelect.appendChild(opt);

        const item = document.createElement("span");
        item.className = "legend-item";
        item.dataset.group = g;
        item.innerHTML = `<span class="dot" style="background:${colorFor(g)}"></span>${g} (${groupCounts[g]})`;
        item.addEventListener("click", () => {
          filterSelect.value = filterSelect.value === g ? "" : g;
          filterSelect.dispatchEvent(new Event("change"));
        });
        legendEl.appendChild(item);
      }

      const dark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
      const labelColor = dark ? "#e6edf3" : "#161b22";
      const edgeColor = dark ? "#475569" : "#cbd5e1";

      if (typeof window.cytoscape !== "function") {
        document.getElementById("offline-msg").style.display = "block";
        if (data.root) showDetail(data.root, null);
        return;
      }

      const cy = cytoscape({
        container: document.getElementById("graph"),
        elements: [...data.nodes, ...data.edges],
        style: [
          {
            selector: "node",
            style: {
              "background-color": "data(color)",
              "label": "",
              "color": labelColor,
              "font-size": 10,
              "font-weight": 500,
              "text-valign": "bottom",
              "text-margin-y": 4,
              "text-background-color": dark ? "#0d1117" : "#ffffff",
              "text-background-opacity": 0.78,
              "text-background-padding": 2,
              "text-background-shape": "roundrectangle",
              "width": "data(size)",
              "height": "data(size)",
              "border-width": 1.5,
              "border-color": dark ? "#0d1117" : "#ffffff"
            }
          },
          {
            selector: "node.show-label",
            style: { "label": "data(shortLabel)" }
          },
          {
            selector: "node.focused, node:selected",
            style: {
              "label": "data(label)",
              "font-size": 11,
              "font-weight": 700,
              "z-index": 20,
              "border-width": 3,
              "border-color": "#f59e0b"
            }
          },
          {
            selector: "node.neighbor",
            style: {
              "label": "data(shortLabel)",
              "z-index": 15,
              "border-width": 2,
              "border-color": labelColor
            }
          },
          {
            selector: "edge",
            style: {
              "width": 1,
              "opacity": 0.38,
              "line-color": edgeColor,
              "target-arrow-color": edgeColor,
              "target-arrow-shape": "triangle",
              "curve-style": "bezier",
              "arrow-scale": 0.65
            }
          },
          {
            selector: "edge.focused-edge",
            style: {
              "width": 2,
              "opacity": 0.92,
              "line-color": "#f59e0b",
              "target-arrow-color": "#f59e0b",
              "z-index": 10
            }
          },
          {
            selector: ".dim",
            style: { "opacity": 0.09 }
          },
          {
            selector: ".hidden-isolated, .hidden-skills",
            style: { "display": "none" }
          }
        ],
        layout: {
          name: "cose",
          animate: false,
          padding: 48,
          nodeRepulsion: 24000,
          idealEdgeLength: 130,
          edgeElasticity: 80,
          gravity: 0.25
        },
        wheelSensitivity: 0.25
      });

      function layoutOpts(name) {
        if (name === "cose") {
          return { name: "cose", animate: false, padding: 48, nodeRepulsion: 24000, idealEdgeLength: 130, edgeElasticity: 80, gravity: 0.25 };
        }
        return { name, animate: false, padding: 48 };
      }

      let focusedId = null;

      function applyVisibility() {
        const q = document.getElementById("search").value.trim().toLowerCase();
        const g = filterSelect.value;
        const hideIsolated = document.getElementById("hide-isolated").checked;
        const showSkills = document.getElementById("show-skills").checked || g === "skills" || q.length > 0;

        for (const item of legendEl.querySelectorAll(".legend-item")) {
          item.classList.toggle("active", item.dataset.group === g);
        }

        cy.nodes().forEach((n) => {
          const d = n.data();
          const hideSkill = !showSkills && d.group === "skills";
          n.toggleClass("hidden-skills", hideSkill);
          const isolated = hideIsolated && d.degree === 0;
          n.toggleClass("hidden-isolated", isolated);
          const hay = (d.label + " " + d.id + " " + d.group).toLowerCase();
          const matches = (!q || hay.includes(q)) && (!g || d.group === g);
          n.toggleClass("dim", !matches);
          // Show labels only on important hubs (or search hits) so the canvas stays readable
          n.toggleClass("show-label", (!q && d.degree >= 4) || (q.length > 0 && matches));
        });
        cy.edges().forEach((edge) => {
          const s = edge.source();
          const t = edge.target();
          edge.toggleClass("hidden-skills", s.hasClass("hidden-skills") || t.hasClass("hidden-skills"));
          edge.toggleClass("hidden-isolated", s.hasClass("hidden-isolated") || t.hasClass("hidden-isolated"));
          edge.toggleClass("dim", s.hasClass("dim") || t.hasClass("dim"));
        });
        if (focusedId) applyFocus(focusedId);
      }

      function applyFocus(nodeId) {
        cy.elements().removeClass("focused neighbor focused-edge");
        if (!nodeId) {
          applyFocusClear();
          return;
        }
        const el = cy.getElementById(nodeId);
        if (!el || !el.length) return;
        const hood = el.closedNeighborhood();
        cy.elements().addClass("dim");
        hood.removeClass("dim");
        el.addClass("focused");
        el.neighborhood("node").addClass("neighbor");
        el.connectedEdges().addClass("focused-edge");
      }

      function applyFocusClear() {
        focusedId = null;
        cy.elements().removeClass("focused neighbor focused-edge");
      }

      function renderConnList(sectionId, countId, listId, targets) {
        const sec = document.getElementById(sectionId);
        const list = document.getElementById(listId);
        list.innerHTML = "";
        document.getElementById(countId).textContent = targets.length;
        if (!targets.length) {
          sec.hidden = true;
          return;
        }
        sec.hidden = false;
        for (const tid of targets) {
          const li = document.createElement("li");
          const a = document.createElement("a");
          a.className = "conn-link";
          a.textContent = (nodeMap[tid] && nodeMap[tid].label) || tid;
          a.title = tid;
          a.addEventListener("click", () => showDetail(tid, cy));
          li.appendChild(a);
          list.appendChild(li);
        }
      }

      function showDetail(nodeId, cyInst) {
        const d = nodeMap[nodeId];
        if (!d) return;
        document.getElementById("detail-empty").hidden = true;
        document.getElementById("detail-content").hidden = false;

        const chip = document.getElementById("detail-group");
        chip.textContent = d.group;
        chip.style.background = d.color;
        document.getElementById("detail-title").textContent = d.label;
        document.getElementById("detail-id").textContent = d.id;
        document.getElementById("detail-open").href = d.href;
        document.getElementById("detail-index").href = `index.html#doc=${encodeURIComponent(d.id)}`;
        const folderBtn = document.getElementById("detail-folder");
        const parentDir = d.id.includes("/") ? d.id.split("/").slice(0, -1).join("/") : "";
        if (parentDir) {
          folderBtn.href = `index.html#dir=${encodeURIComponent(parentDir)}`;
          folderBtn.hidden = false;
        } else {
          folderBtn.hidden = true;
        }

        const outs = outEdges[nodeId] || [];
        const ins = inEdges[nodeId] || [];
        document.getElementById("detail-degree").textContent =
          `Connections: ${d.degree} (${outs.length} out, ${ins.length} in)`;

        renderConnList("out-section", "out-count", "out-list", outs);
        renderConnList("in-section", "in-count", "in-list", ins);

        if (cyInst) {
          cyInst.elements().unselect();
          const el = cyInst.getElementById(nodeId);
          if (el && el.length) {
            if (el.hasClass("hidden-skills")) {
              document.getElementById("show-skills").checked = true;
            }
            if (el.hasClass("hidden-isolated")) {
              document.getElementById("hide-isolated").checked = false;
            }
            focusedId = nodeId;
            applyVisibility();
            el.select();
            cyInst.animate({ center: { eles: el }, zoom: Math.max(cyInst.zoom(), 1.0) }, { duration: 180 });
          }
        }
      }

      cy.on("tap", "node", (evt) => showDetail(evt.target.id(), cy));
      cy.on("dbltap", "node", (evt) => {
        window.location.href = `index.html#doc=${encodeURIComponent(evt.target.id())}`;
      });
      cy.on("tap", (evt) => {
        if (evt.target === cy) {
          cy.elements().unselect();
          applyFocusClear();
          applyVisibility();
        }
      });

      document.getElementById("search").addEventListener("input", () => { applyFocusClear(); applyVisibility(); });
      filterSelect.addEventListener("change", () => { applyFocusClear(); applyVisibility(); });
      document.getElementById("hide-isolated").addEventListener("change", () => {
        applyVisibility();
        cy.layout(layoutOpts(document.getElementById("layout").value)).run();
      });
      document.getElementById("show-skills").addEventListener("change", () => {
        applyFocusClear();
        applyVisibility();
        cy.layout(layoutOpts(document.getElementById("layout").value)).run();
      });
      document.getElementById("layout").addEventListener("change", (e) => {
        cy.layout(layoutOpts(e.target.value)).run();
      });
      document.getElementById("reset").addEventListener("click", () => {
        document.getElementById("search").value = "";
        filterSelect.value = "";
        document.getElementById("show-skills").checked = false;
        applyFocusClear();
        applyVisibility();
        cy.layout(layoutOpts(document.getElementById("layout").value)).run();
      });

      applyVisibility();
      cy.layout(layoutOpts("cose")).run();
      const rawHash = window.location.hash ? window.location.hash.slice(1) : "";
      const hashNode = rawHash.startsWith("node=") ? decodeURIComponent(rawHash.slice(5)) : "";
      if (hashNode && nodeMap[hashNode]) showDetail(hashNode, cy);
      else if (data.root) {
        // Start focused cleanly without hiding the whole overview
        showDetail(data.root, null);
        cy.fit(cy.elements(":visible"), 48);
      }
    })();
  </script>
</body>
</html>
HTML_TAIL
} > "$TMP_HTML"

chmod 644 "$TMP_HTML"
mv "$TMP_HTML" "$OUT_FILE"

printf 'Generated %s (%d nodes, %d edges).\n' "${OUT_FILE##*/}" "${#NODE_LIST[@]}" "${#EDGES[@]}"
