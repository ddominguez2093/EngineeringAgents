#!/usr/bin/env bash
#
# Guardrail PreToolUse del plugin engineering-agentic-flow.
# Bloquea comandos destructivos y el acceso a archivos de secretos ANTES de ejecutarse.
# Recibe el evento JSON por stdin y responde con permissionDecision=deny.
#
# Lee el JSON con `jq` o, si no esta (comun en Windows), con Python. Si no hay
# ninguno de los dos, deja pasar pero avisa por stderr.

set -euo pipefail

PY=""
for p in python3 python py; do
  # En Windows, "python3" puede ser el alias de la Microsoft Store que no ejecuta nada.
  if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY="$p"; break
  fi
done

if ! command -v jq >/dev/null 2>&1 && [ -z "$PY" ]; then
  echo "engineering-agentic-flow: ni jq ni python disponibles; guardrail de seguridad deshabilitado." >&2
  exit 0
fi

INPUT="$(cat)"

# Depuracion: con .agentflow/hook-debug (o AGENTFLOW_HOOK_DEBUG=1) guarda cada evento recibido.
# Rutas absolutas desde la ubicacion del script: no dependen del directorio de trabajo.
AFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
if [ "${AGENTFLOW_HOOK_DEBUG:-}" = 1 ] || [ -f "$AFDIR/hook-debug" ]; then
  mkdir -p "$AFDIR/logs" 2>/dev/null \
    && printf '{"hook":"security-check","event":%s}\n' "$INPUT" >> "$AFDIR/logs/hook-payloads.log" 2>/dev/null || true
fi

# field <ruta.json> [alternativa]: primer valor no vacio de las rutas dadas.
field() {
  if command -v jq >/dev/null 2>&1; then
    local q=".$1"; [ $# -gt 1 ] && q="$q // .$2"
    printf '%s' "$INPUT" | jq -r "$q // empty"
  else
    printf '%s' "$INPUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
for path in sys.argv[1:]:
    v = d
    for k in path.split("."):
        v = v.get(k) if isinstance(v, dict) else None
    if v:
        print(v); break
' "$@"
  fi
}

# Dos runtimes mandan formatos distintos por stdin:
#   Claude Code: {"tool_name": "Bash", "tool_input": {"command": ...}}
#   Antigravity: {"toolCall": {"name": "run_command", "args": {"CommandLine": ...}}}
# Antigravity responde {"decision": "deny", "reason": ...} en stdout.
AG=0
if [ -n "$(field toolCall.name)" ]; then AG=1; fi

deny() {
  if [ "$AG" = 1 ]; then
    if command -v jq >/dev/null 2>&1; then
      jq -n --arg reason "$1" '{decision: "deny", reason: $reason}'
    else
      "$PY" -c 'import json, sys; print(json.dumps({"decision": "deny", "reason": sys.argv[1]}))' "$1"
    fi
  elif command -v jq >/dev/null 2>&1; then
    jq -n --arg reason "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $reason}}'
  else
    "$PY" -c 'import json, sys; print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": sys.argv[1]}}))' "$1"
  fi
  exit 0
}

# Todos los textos de los argumentos de la herramienta (Antigravity no documenta el
# nombre del campo de ruta de cada herramienta, asi que se revisan todos).
arg_strings() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$INPUT" | jq -r '[.toolCall.args | .. | strings] | .[]' 2>/dev/null
  else
    printf '%s' "$INPUT" | "$PY" -c '
import json, sys
def walk(o):
    if isinstance(o, str): yield o
    elif isinstance(o, dict):
        for v in o.values(): yield from walk(v)
    elif isinstance(o, list):
        for v in o: yield from walk(v)
for s in walk(json.load(sys.stdin).get("toolCall", {}).get("args", {})): print(s)
'
  fi
}

TOOL="$(field tool_name)"
if [ "$AG" = 1 ]; then
  case "$(field toolCall.name)" in
    run_command) TOOL=Bash ;;
    *read*|*view*|*write*|*create*|*edit*|*replace*) TOOL=Write ;;
    *) TOOL="" ;;
  esac
fi

# Archivos de secretos, por nombre de archivo o carpeta. No se bloquea codigo
# fuente que solo mencione "credentials" en su nombre (CredentialsRepository.kt).
# Las comparaciones usan <<< y no una tuberia: con pipefail, `grep -q` corta la tuberia al
# encontrar algo y un texto largo se tomaria como "no coincide", o sea, permitido.
SECRET_RE='(^|/)(\.env(\.[^/]*)?|id_(rsa|dsa|ecdsa|ed25519)|[^/]*\.(pem|key|p12|pfx|jks|keystore|mobileprovision)|credentials(\.json)?|secrets?\.(json|ya?ml|properties)|google-services\.json|GoogleService-Info\.plist|\.netrc|\.npmrc)$|(^|/)\.(aws|ssh|gnupg)/'
ALLOW_RE='(^|/)\.env\.(example|sample|template|dist)$'

is_secret() {
  if grep -qE "$ALLOW_RE" <<< "$1"; then return 1; fi
  grep -qE "$SECRET_RE" <<< "$1"
}

# rm recursivo cuyo objetivo es la raiz o el home (con o sin comillas, con o sin /*).
RM_RE='(^|[;&|[:space:]])rm[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*[rR][a-zA-Z]*[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*(--[[:space:]]+)?["'"'"']?(/|~|\$HOME|\$\{HOME\})/?\*?["'"'"']?([[:space:]]|;|&|$)'

case "$TOOL" in
  Bash)
    CMD="$(field tool_input.command toolCall.args.CommandLine)"
    if grep -qE "$RM_RE" <<< "$CMD"; then
      deny "Comando destructivo bloqueado (rm recursivo sobre / o el home). Requiere aprobacion humana."
    fi
    if grep -qE '\b(curl|wget)\b[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(sh|bash|zsh)\b' <<< "$CMD"; then
      deny "Descarga y ejecucion directa (curl | sh) bloqueada."
    fi
    if grep -qE 'git[[:space:]]+push\b.*(--force|[[:space:]]-f\b)' <<< "$CMD" \
       && grep -qE '\b(main|master|develop)\b' <<< "$CMD"; then
      deny "Force-push a main/master/develop bloqueado."
    fi
    if grep -qE '\b(chmod|chown)[[:space:]]+-R[[:space:]]+777' <<< "$CMD"; then
      deny "Permisos 777 recursivos bloqueados."
    fi
    ;;
  Write|Edit|Read)
    # Windows entrega rutas con "\"; se normalizan a "/" para las expresiones.
    if [ "$AG" = 1 ]; then
      FILES="$(arg_strings | tr '\\' '/')"
    else
      FILES="$(field tool_input.file_path tool_input.path | tr '\\' '/')"
    fi
    while IFS= read -r FILE; do
      if [ -n "$FILE" ] && is_secret "$FILE"; then
        deny "Acceso a archivo de secretos bloqueado ($FILE). Los agentes no leen ni escriben credenciales."
      fi
    done <<< "$FILES"
    ;;
esac

# Antigravity espera una decision explicita; Claude Code trata el silencio como permitir.
if [ "$AG" = 1 ]; then echo '{"decision": "allow"}'; fi
exit 0
