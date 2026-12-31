#!/usr/bin/env bash
# Validacion estatica: sintaxis, shellcheck, JSON, frontmatter y workflows.
. "$(dirname "$0")/lib.sh"
cd "$REPO" || exit 1

while read -r f; do bash -n "$f"; eq "bash -n $f" 0 $?; done < <(git ls-files '*.sh')
git ls-files -z '*.sh' | xargs -0 shellcheck -x -P tests -S warning; eq "shellcheck" 0 $?
while read -r f; do python3 -I -m json.tool "$f" >/dev/null; eq "JSON $f" 0 $?; done < <(git ls-files '*.json')

# front <archivo> <clave>: valor en el frontmatter.
front() { awk -v k="$2: " 'NR==1 && $0!="---" {exit} NR>1 && $0=="---" {exit} index($0,k)==1 {print substr($0,length(k)+1)}' "$1"; }
P=plugins/engineering-agentic-flow
for f in "$P"/agents/*.md; do
  eq "$f: name coincide con el archivo" "$(basename "$f" .md)" "$(front "$f" name)"
  has "$f: model" '^(haiku|sonnet|opus)$' "$(front "$f" model)"
  has "$f: description" . "$(front "$f" description)"
done
for f in "$P"/skills/*/SKILL.md; do
  eq "$f: name coincide con la carpeta" "$(basename "$(dirname "$f")")" "$(front "$f" name)"
  has "$f: description" . "$(front "$f" description)"
done
for f in "$P"/commands/*.md; do has "$f: description" . "$(front "$f" description)"; done

actionlint; eq "actionlint" 0 $?
UNPINNED="$(grep -nE '^[[:space:]-]*uses:' .github/workflows/*.yml | grep -vE '@[0-9a-f]{40}( |$)|uses: \./')"
eq "acciones fijadas a SHA" "" "$UNPINNED"
finish
