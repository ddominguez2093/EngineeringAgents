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

# Separa un comando de shell en palabras (respeta comillas, $(...), heredocs y
# `bash -c`) para no confundir un mensaje de commit con un comando. Imprime:
#   R <palabra>   posible archivo que el comando lee
#   F <destino>   destino de un force-push; "?" si no nombra una rama literal
# No cubre interpretes (python -c, node -e) ni rutas armadas con variables.
inspect_command() {
  LC_ALL=C awk '
  function base(w) { sub(/^.*\//, "", w); return w }
  function add(d) {
    if (!has[d]) return
    if (redir[d] == "<") print "R " cur[d]
    else if (redir[d] == "") W[d, ++n[d]] = cur[d]
    redir[d] = ""; cur[d] = ""; has[d] = 0
  }
  function reset(d) { n[d] = 0; cur[d] = ""; has[d] = 0; redir[d] = ""; q[d] = "" }
  function flush(d) { add(d); command(d); n[d] = 0; redir[d] = "" }
  function command(d,   i, c, w, last, skip) {
    for (i = 1; i <= n[d]; i++) {
      w = W[d, i]
      if (w ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || w ~ /^(if|then|elif|else|while|until|do|!|[{])$/) continue
      break
    }
    # Envoltorios: salta sus opciones hasta el primer comando que interesa.
    if (base(W[d, i]) ~ /^(sudo|env|command|exec|xargs|time|timeout|nohup|nice)$/ && i <= n[d])
      while (++i <= n[d] && base(W[d, i]) !~ known) ;
    if (i > n[d]) return
    c = base(W[d, i])
    if (c ~ shells) { for (i++; i <= n[d]; i++) if (W[d, i] ~ /[ \t\n]/) scan(W[d, i], d + 1); return }
    if (c == "git") { push(d, i + 1); return }
    if (c !~ readers) return
    last = n[d]
    if (c ~ /^(cp|scp|rsync)$/) last--             # el ultimo es el destino
    skip = (c ~ /^(e?grep|fgrep|rg|sed|g?awk|jq)$/) # el primero es el patron
    for (i++; i <= last; i++) {
      w = W[d, i]
      if (w ~ /^-/) { if (c !~ /^(jq|g?awk)$/ && w ~ /^(-[a-zA-Z]*e.+|--(regexp|expression)=.*)$/) skip = 0; continue }
      if (skip) { skip = 0; continue }
      print "R " w
    }
  }
  function push(d, i,   w, force, all, pos, refs, r, dst) {
    for (; i <= n[d] && W[d, i] ~ /^-/; i++)
      if (W[d, i] ~ /^(-C|-c|--git-dir|--work-tree|--namespace)$/) i++
    if (W[d, i] != "push" || i > n[d]) return
    for (i++; i <= n[d]; i++) {
      w = W[d, i]
      if (w ~ /^(-o|--push-option|--repo|--receive-pack|--exec)$/) { i++; continue }
      if (w == "--mirror") { force = 1; all = 1 }
      else if (w ~ /^--(all|branches)$/) all = 1
      else if (w ~ /^(--force|--force-with-lease(=.*)?|-[a-zA-Z]*f[a-zA-Z]*)$/) force = 1
      else if (w !~ /^-/ && ++pos > 1) refs[pos - 1] = w
    }
    if (force && (all || pos < 2)) print "F ?"
    for (r = 1; r < pos; r++) {
      dst = refs[r]
      if (!force && dst !~ /^[+]/) continue
      sub(/^[+]/, "", dst); sub(/^.*:/, "", dst); sub(/^refs\/heads\//, "", dst)
      print "F " (dst ~ /^(HEAD|@)?$|[$*]/ ? "?" : dst)
    }
  }
  # Cada $(...), (...) o `...` abre un nivel propio y al cerrar sigue el de afuera.
  function scan(s, d,   i, L, ch, two, top, nh, h, hd, sh, dash, e, line, body, j, t, start, found) {
    top = d; reset(d); L = length(s)
    for (i = 1; i <= L; i++) {
      ch = substr(s, i, 1); two = substr(s, i, 2)
      if (q[d] == SQ) { if (ch == SQ) q[d] = ""; else cur[d] = cur[d] ch; continue }
      if (ch == "\\") {
        t = substr(s, ++i, 1)
        if (t == "\n") continue
        if (q[d] == "\"" && t !~ /["\\$`]/) cur[d] = cur[d] ch
        cur[d] = cur[d] t; has[d] = 1; continue
      }
      if (ch == "`" && d > top && open[d] == "`") { flush(d); d--; continue }
      if (two == "$(" || ch == "`") {
        cur[d] = cur[d] "$"; has[d] = 1
        if (ch != "`") i++
        open[++d] = ch; reset(d); continue
      }
      if (q[d] == "\"") { if (ch == "\"") q[d] = ""; else cur[d] = cur[d] ch; continue }
      if (ch == "\"" || ch == SQ) { q[d] = ch; has[d] = 1; continue }
      if (ch == "(") { add(d); open[++d] = ch; reset(d); continue }
      if (ch == ")") { flush(d); if (d > top) d--; continue }
      if (ch == "#" && !has[d]) { while (i < L && substr(s, i + 1, 1) != "\n") i++; continue }
      if (substr(s, i, 3) == "<<<") { add(d); redir[d] = ">"; i += 2; continue }
      if (two == "<<") {
        add(d); i += 2; dash = 0
        if (substr(s, i, 1) == "-") { dash = 1; i++ }
        while (substr(s, i, 1) ~ /[ \t]/) i++
        for (t = ""; i <= L && (ch = substr(s, i, 1)) !~ /[ \t\n;|&<>()]/; i++) if (ch !~ /["\\]/ && ch != SQ) t = t ch
        i--; h[++nh] = t; hd[nh] = dash; sh[nh] = (base(W[d, 1]) ~ shells && n[d] > 0)
        continue
      }
      if (ch == "<" || ch == ">") {
        add(d); redir[d] = ch
        while (substr(s, i + 1, 1) ~ /[>&|]/) i++
        continue
      }
      if (ch ~ /[;|&\n]/) {
        flush(d)
        if (ch == "\n" && nh) {      # cuerpo de heredoc: es texto, salvo que lo lea un shell
          for (j = 1; j <= nh; j++) {
            body = ""; start = i; found = 0
            while (i < L) {
              t = substr(s, i + 1); e = index(t, "\n")
              line = e ? substr(t, 1, e - 1) : t
              i += length(line) + (e ? 1 : 0)
              if (hd[j]) sub(/^\t+/, "", line)
              if (line == h[j]) { found = 1; break }
              body = body line "\n"
            }
            if (!found) { i = start; break }   # no era heredoc, p. ej. $((1<<2))
            if (sh[j]) scan(body, d + 1)
          }
          nh = 0
        }
        continue
      }
      if (ch ~ /[ \t\r]/) { add(d); continue }
      cur[d] = cur[d] ch; has[d] = 1
    }
    for (; d >= top; d--) flush(d)
  }
  BEGIN {
    SQ = "\047"
    shells = "^(ba|z|da)?sh$|^eval$"
    readers = "^(cat|tac|nl|head|tail|less|more|bat|od|xxd|hexdump|strings|base64|sort|uniq|cut|paste|diff|source|[.]|cp|scp|rsync|e?grep|fgrep|rg|sed|g?awk|jq)$"
    known = shells "|^git$|" readers
  }
  { all = all $0 "\n" }
  END { scan(all, 1) }'
}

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
    FOUND="$(printf '%s' "$CMD" | inspect_command)"
    if grep -qE '^F (main|master|develop)$' <<< "$FOUND"; then
      deny "Force-push a main/master/develop bloqueado."
    fi
    if grep -qE '^F \?$' <<< "$FOUND"; then
      deny "Force-push sin rama explicita bloqueado: podria caer en main. Nombra la rama: git push --force-with-lease origin feature/<id>."
    fi
    while IFS= read -r FILE; do
      # "cat .env*" tambien lee .env: se quita el comodin final antes de comparar.
      if [ -n "$FILE" ] && is_secret "${FILE%\*}"; then
        deny "Lectura de archivo de secretos bloqueada ($FILE). Los agentes no leen credenciales."
      fi
    done <<< "$(printf '%s\n' "$FOUND" | sed -n 's/^R //p')"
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
