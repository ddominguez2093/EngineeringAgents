#!/usr/bin/env bash
# sync-antigravity.sh: genera .agents/ y .agentflow/ en un repo, y es idempotente.
. "$(dirname "$0")/lib.sh"
SYNC="$REPO/scripts/sync-antigravity.sh"
R="$TMP/app"; new_repo "$R"
mkdir -p "$R/.claude/rules"; printf '# Estilo\n\nTexto.\n' > "$R/.claude/rules/estilo.md"

bash "$SYNC" --dry-run "$R" >/dev/null; eq "dry-run sale 0" 0 $?
eq "dry-run no escribe" "" "$(find "$R" -name .agents -o -name .agentflow -o -name AGENTS.md)"

bash "$SYNC" "$R" >/dev/null; eq "sync sale 0" 0 $?
for a in "$PLUGIN"/agents/*.md; do
  has "agente $(basename "$a")" '^subagent: true$' "$(cat "$R/.agents/agents/$(basename "$a")")"
done
for c in "$PLUGIN"/commands/*.md; do
  F="$(cat "$R/.agents/skills/$(basename "$c" .md)/SKILL.md")"
  has "comando $(basename "$c") como skill" '^name: eng-' "$F"
  # shellcheck disable=SC2016  # se busca el texto literal
  hasnt "comando $(basename "$c") sin variables de Claude" '\$ARGUMENTS|\$\{CLAUDE_PLUGIN_ROOT\}' "$F"
done
for f in "$PLUGIN"/scripts/*.sh; do cmp -s "$f" "$R/.agentflow/$(basename "$f")"; eq "copia $(basename "$f")" 0 $?; done
has "regla con trigger" '^trigger: always_on$' "$(cat "$R/.agents/rules/estilo.md")"
python3 -I -m json.tool "$R/.agents/hooks.json" >/dev/null; eq "hooks.json valido" 0 $?

# El guardrail instalado funciona desde su nueva ubicacion.
has "hook instalado niega" '"deny"' "$(echo '{"toolCall":{"name":"view_file","args":{"AbsolutePath":"/r/.env"}}}' | bash "$R/.agentflow/hooks/security-check.sh")"

sum() { (cd "$R" && find .agents .agentflow AGENTS.md -type f ! -name .sync-meta -exec cksum {} + | sort); }
BEFORE="$(sum)"; bash "$SYNC" "$R" >/dev/null
eq "segunda corrida no cambia nada" "$BEFORE" "$(sum)"
finish
