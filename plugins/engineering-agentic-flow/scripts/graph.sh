#!/usr/bin/env bash
#
# Construye o actualiza el grafo de codigo del repo con graphify (solo AST local:
# sin LLM, sin costo de tokens). El grafo es OBLIGATORIO para el flujo: si graphify
# no esta instalado o falla, termina con error y el flujo se detiene.
#
# Salida: 0 grafo listo · 1 fallo al generar · 4 graphify no instalado
#
#   graph.sh [--global] [--html]
#
#   --global  agrega o actualiza este repo en el grafo global (~/.graphify/global-graph.json)
#             para consultar entre repos (por ejemplo, la app web y su API).
#   --html    genera las vistas para el navegador: graph.html (red interactiva) y
#             GRAPH_TREE.html (arbol por carpetas), y las abre si hay un navegador.
#
set -uo pipefail

GLOBAL=0; HTML=0
for a in "$@"; do
  case "$a" in
    --global) GLOBAL=1 ;;
    --html)   HTML=1 ;;
    *) echo "opcion desconocida: $a" >&2; exit 2 ;;
  esac
done

if ! command -v graphify >/dev/null 2>&1; then
  echo "GRAFO: REQUERIDO y no instalado. Instala con: uv tool install graphifyy"
  exit 4
fi

PY=""
for p in python3 python py; do
  # En Windows, "python3" puede ser el alias de la Microsoft Store que no ejecuta nada.
  if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY="$p"; break
  fi
done
if [ -z "$PY" ]; then
  echo "GRAFO: falta Python 3 (graphify tambien lo necesita)"; exit 4
fi

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT" || exit 2
OUT="graphify-out/graph.json"
LOG="$ROOT/.agentflow/logs/graph.log"; mkdir -p "$(dirname "$LOG")"

# El grafo, los logs y los scripts copiados del plugin son locales: que no aparezcan
# como archivos nuevos en git ni en verify.sh. Planes, context.md y verify.conf si se versionan.
EXCLUDE="$(git rev-parse --git-path info/exclude 2>/dev/null || true)"
if [ -n "$EXCLUDE" ]; then
  mkdir -p "$(dirname "$EXCLUDE")"
  for p in 'graphify-out/' '.agentflow/logs/' '.agentflow/*.sh' '.agentflow/semgrep-flutter.yml'; do
    grep -qxF "$p" "$EXCLUDE" 2>/dev/null || echo "$p" >> "$EXCLUDE"
  done
fi

# Marca propia del estado del codigo (HEAD + cambios sin commit): graphify update
# no refresca built_at_commit, asi que no sirve para saber si el grafo esta al dia.
STAMP_FILE="graphify-out/.agentflow-stamp"
stamp() {
  { git rev-parse HEAD 2>/dev/null
    git status --porcelain --untracked-files=normal -- . ':!graphify-out' ':!.agentflow' 2>/dev/null
    git diff HEAD -- . ':!graphify-out' ':!.agentflow' 2>/dev/null; } | git hash-object --stdin
}

node_count() {
  "$PY" -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["nodes"]))' "$OUT" 2>/dev/null
}

STAMP="$(stamp)"
STATUS=0
if [ -z "$(node_count)" ]; then
  ACTION="construido"
  rm -f "$OUT" "$STAMP_FILE"   # graphify no reconstruye sobre un graph.json ilegible
  graphify extract . --code-only >"$LOG" 2>&1 || STATUS=$?
elif [ "$(cat "$STAMP_FILE" 2>/dev/null)" != "$STAMP" ]; then
  ACTION="actualizado"
  graphify update . >"$LOG" 2>&1 || STATUS=$?
else
  ACTION="al dia"; : >"$LOG"
fi

if [ "$STATUS" != 0 ] || [ -z "$(node_count)" ]; then
  rm -f "$STAMP_FILE"
  echo "GRAFO: fallo al generar (log: ${LOG#"$ROOT"/})"
  tail -n 15 "$LOG" | sed 's/^/    | /'
  exit 1
fi

echo "$STAMP" > "$STAMP_FILE"
NODES="$(node_count)"
echo "GRAFO: $ACTION — $NODES nodos — $OUT"
grep -h 'syntax errors' "$LOG" 2>/dev/null | sed 's/^ */AVISO: /' | head -3

if [ "$GLOBAL" = 1 ]; then
  TAG="$(basename "$ROOT")"
  if graphify global add "$OUT" --as "$TAG" >>"$LOG" 2>&1; then
    echo "GLOBAL: '$TAG' en $(graphify global path 2>/dev/null | sed 's/^Global graph: //')"
  else
    echo "GLOBAL: fallo al agregar '$TAG' (log: ${LOG#"$ROOT"/})"
  fi
fi

if [ "$HTML" = 1 ]; then
  # cluster-only refresca las comunidades tras un update (--no-label: sin LLM).
  if graphify cluster-only . --no-label --no-viz >>"$LOG" 2>&1 \
     && graphify export html --graph "$OUT" >>"$LOG" 2>&1 \
     && graphify tree --graph "$OUT" --output graphify-out/GRAPH_TREE.html --label "$(basename "$ROOT")" >>"$LOG" 2>&1; then
    echo "VISTA: $ROOT/graphify-out/graph.html (red) · $ROOT/graphify-out/GRAPH_TREE.html (arbol)"
    case "$(uname -s)" in
      Darwin) open graphify-out/graph.html graphify-out/GRAPH_TREE.html ;;
      MINGW*|MSYS*|CYGWIN*) cmd.exe //c start "" "graphify-out\\graph.html" >/dev/null 2>&1
                            cmd.exe //c start "" "graphify-out\\GRAPH_TREE.html" >/dev/null 2>&1 ;;
      *) false ;;
    esac || if command -v xdg-open >/dev/null 2>&1 && [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
      xdg-open graphify-out/graph.html >/dev/null 2>&1 &
    fi
  else
    echo "VISTA: fallo al generar (log: ${LOG#"$ROOT"/})"
  fi
fi
