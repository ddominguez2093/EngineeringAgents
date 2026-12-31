# shellcheck shell=bash
# Utilidades minimas de prueba. Cada archivo de prueba hace `. lib.sh` y termina en `finish`.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC2034  # lo usan los archivos que cargan este
PLUGIN="$REPO/plugins/engineering-agentic-flow"
TMP="$(mktemp -d)"
TMP="$(cd "$TMP" && pwd -P)"   # en macOS /var es un enlace a /private/var
trap 'rm -rf "$TMP"' EXIT
# Aislado de la maquina: sin la configuracion de git ni los plugins de quien lo corre.
export HOME="$TMP/home" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
unset CLAUDE_PLUGIN_ROOT CLAUDECODE AGENTFLOW_RUNTIME AGENTFLOW_HOOK_DEBUG
mkdir -p "$HOME"
PASS=0; FAIL=0

ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); printf 'FALLA %s\n      esperado: %s\n      obtenido: %s\n' "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1" "$2" "$3"; fi; }           # nombre esperado obtenido
has() { if grep -qE -- "$2" <<< "$3"; then ok; else bad "$1" "/$2/" "$3"; fi; } # nombre regex obtenido
hasnt() { if grep -qE -- "$2" <<< "$3"; then bad "$1" "sin /$2/" "$3"; else ok; fi; }

# new_repo <ruta>: repo con un commit en main.
new_repo() {
  git init -q "$1" && git -C "$1" symbolic-ref HEAD refs/heads/main
  git -C "$1" commit -q --allow-empty -m inicial
}
# stub <carpeta> <nombre> <cuerpo>: ejecutable falso para poner al frente del PATH.
stub() { mkdir -p "$1"; printf '#!/usr/bin/env bash\n%s\n' "$3" > "$1/$2"; chmod +x "$1/$2"; }

finish() { echo "$(basename "$0"): $PASS bien, $FAIL mal"; [ "$FAIL" = 0 ]; }
