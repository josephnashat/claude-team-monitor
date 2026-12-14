#!/usr/bin/env bash
# Deploy step: give every dashboard file a version in its URL, so browsers load fresh files after
# each update. Usage: tools/stamp-panel.sh <panel folder> <version>. Runs on a throwaway checkout.
set -euo pipefail
dir="$1"; v="$2"
[[ "$v" =~ ^[A-Za-z0-9]+$ ]] || { echo "bad version: $v" >&2; exit 1; }
# Every module import of a local file, the same way everywhere, so each module loads exactly once.
sed -i -E "s#(from '\./[A-Za-z0-9_-]+\.js)'#\1?v=$v'#g" "$dir"/js/*.js
sed -i -E "s#href=\"styles\.css\"#href=\"styles.css?v=$v\"#; s#src=\"js/app\.js\"#src=\"js/app.js?v=$v\"#; s#src=\"js/config\.local\.js\"#src=\"js/config.local.js?v=$v\"#" "$dir/index.html"
sed -i "s#'__BUILD__'#'$v'#" "$dir/js/build.js"
printf '{"v":"%s"}\n' "$v" > "$dir/version.json"
# Fail the deploy if any local import was missed.
if grep -nE "from '\./[A-Za-z0-9_-]+\.js'" "$dir"/js/*.js; then echo "unstamped import" >&2; exit 1; fi
grep -q "app.js?v=$v" "$dir/index.html" || { echo "index.html not stamped" >&2; exit 1; }
