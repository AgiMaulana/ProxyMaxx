#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/_site}"
template="$root/site/docs.html"
docs="$root/docs"

if ! command -v pandoc >/dev/null 2>&1; then
  echo "pandoc is required to render docs/" >&2
  exit 1
fi

mkdir -p "$out/docs"

doc_title() {
  local title
  title="$(awk '/^# /{sub(/^# /, ""); print; exit}' "$1")"
  if [ -z "$title" ]; then
    title="$(basename "$1" .md)"
  fi
  printf '%s\n' "$title"
}

doc_summary() {
  awk '
    /^# / { seen = 1; next }
    seen && /^[[:space:]]*$/ { if (buf != "") exit; next }
    seen && /^[[:space:]]*(```|\||-|\*|>|[0-9]+\.)/ { exit }
    seen { buf = buf (buf == "" ? "" : " ") $0 }
    END {
      gsub(/`/, "", buf)
      while (match(buf, /\[[^]]*\]\([^)]*\)/)) {
        label = substr(buf, RSTART + 1, index(substr(buf, RSTART), "]") - 2)
        buf = substr(buf, 1, RSTART - 1) label substr(buf, RSTART + RLENGTH)
      }
      gsub(/\*\*|__/, "", buf)
      gsub(/[[:space:]]+/, " ", buf)
      sub(/^ /, "", buf)
      if (length(buf) > 150) {
        cut = substr(buf, 1, 150)
        sub(/[[:space:]][^[:space:]]*$/, "", cut)
        buf = cut "…"
      }
      print buf
    }
  ' "$1"
}

strip_title() {
  awk 'BEGIN { skipped = 0 } !skipped && /^# / { skipped = 1; next } skipped && !started && /^[[:space:]]*$/ { started = 1; next } { started = 1; print }' "$1"
}

slugify() {
  basename "$1" .md
}

# Every Markdown file in docs/ becomes a page. Privacy is pinned first because the app
# links straight to it; the rest follow in filename order.
doc_sources() {
  if [ -f "$docs/privacy.md" ]; then
    printf '%s\n' "$docs/privacy.md"
  fi
  for src in "$docs"/*.md; do
    [ -e "$src" ] || continue
    [ "$(basename "$src")" = "privacy.md" ] && continue
    printf '%s\n' "$src"
  done
}

while IFS= read -r src; do
  slug="$(slugify "$src")"
  title="$(doc_title "$src")"
  body="$(mktemp)"
  strip_title "$src" > "$body"
  pandoc "$body" \
    --from gfm --to html5 --syntax-highlighting=none \
    --template "$template" \
    --metadata title="$title" \
    --metadata slug="$slug" \
    --metadata root="../" \
  | sed -E 's/href="([A-Za-z0-9_./-]+)\.md"/href="\1.html"/g' \
    > "$out/docs/$slug.html"
  rm -f "$body"
  echo "rendered docs/$slug.html"
done < <(doc_sources)

index="$(mktemp)"
trap 'rm -f "$index"' EXIT
{
  echo "Design notes and reference material for ProxyMaxx. Every page below is rendered"
  echo "directly from the Markdown in \`docs/\`, so this site and the repository never drift."
  echo
  while IFS= read -r src; do
    title="$(doc_title "$src")"
    summary="$(doc_summary "$src")"
    if [ -n "$summary" ]; then
      echo "- [$title]($(slugify "$src").html) — $summary"
    else
      echo "- [$title]($(slugify "$src").html)"
    fi
  done < <(doc_sources)
} > "$index"

pandoc "$index" \
  --from gfm --to html5 --syntax-highlighting=none \
  --template "$template" \
  --metadata title="Documentation" \
  --metadata slug="index" \
  --metadata root="../" \
  --metadata index=true \
  > "$out/docs/index.html"
echo "rendered docs/index.html"
