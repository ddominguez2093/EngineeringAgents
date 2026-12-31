#!/usr/bin/env bash
#
# Memoria del proyecto entre tickets: .agentflow/memory.md, un recuerdo por linea y en git.
# Buscar y escribir es local y determinista: no llama a ningun modelo.
#
#   memory.sh find <ruta|palabra> [...]             recuerdos que aplican (maximo 10)
#   memory.sh add <tipo> <id> <rutas> <texto>       tipo: decision | convencion | aprendizaje
#   memory.sh rm <linea>                            borra el recuerdo de esa linea (la que da find)
#   memory.sh check                                 formato y rutas que ya no existen
#
# <rutas>: separadas por coma, relativas a la raiz; admite globs entre comillas
# ('src/pagos/**') o '*' para todo el repo.
#
# Salida: 0 bien · 1 check encontro problemas · 2 uso o recuerdo invalido · 4 falta Python 3
#
set -uo pipefail

PY=""
for p in python3 python py; do
  if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    PY="$p"; break
  fi
done
[ -n "$PY" ] || { echo "MEMORIA: falta Python 3"; exit 4; }

case "${1:-}" in
  find|add|rm|check) ;;
  *) sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
exec "$PY" -I - "$ROOT" "$@" <<'PYEOF'
import os, re, subprocess, sys, unicodedata

for s in (sys.stdout, sys.stderr):
    s.reconfigure(encoding="utf-8", errors="replace")
root, cmd, args = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3:]
os.chdir(root)
REL = ".agentflow/memory.md"
TYPES = ("decision", "convencion", "aprendizaje")
MAX_FOUND, MAX_PER_TICKET, MAX_TEXT = 10, 3, 300
HEADER = "# Memoria del proyecto\n\n"
STOP = set("con del las los para por que una uno sin sus como esta este entre the and for".split())

def die(msg):
    print("MEMORIA: " + msg, file=sys.stderr)
    sys.exit(2)

def norm(s):
    s = unicodedata.normalize("NFKD", s)
    return "".join(c for c in s if not unicodedata.combining(c)).lower()

def load():
    """Lineas del archivo y recuerdos: (numero de linea, tipo, id, rutas, texto)."""
    if not os.path.isfile(REL):
        return [], [], []
    with open(REL, encoding="utf-8") as f:
        lines = f.read().splitlines()
    good, broken = [], []
    for n, line in enumerate(lines, 1):
        if not line.startswith("- "):
            continue
        parts = [p.strip() for p in line[2:].split(" | ", 3)]
        if len(parts) == 4 and norm(parts[0]) in TYPES and all(parts):
            paths = [p.strip() for p in parts[2].split(",") if p.strip()]
            good.append((n, parts[0], parts[1], paths, parts[3]))
        else:
            broken.append(n)
    return lines, good, broken

def save(lines):
    os.makedirs(os.path.dirname(REL), exist_ok=True)
    tmp = REL + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, REL)

def clean(path):
    path = path.strip().replace("\\", "/")
    if path.startswith(root.replace("\\", "/") + "/"):
        path = path[len(root) + 1:]
    while path.startswith("./"):
        path = path[2:]
    return path.rstrip("/")

def glob_re(glob):
    # Solo * ** y ? son especiales: los corchetes son literales (rutas de Next.js como [id]).
    out = ""
    for tok in re.findall(r"\*\*/|\*\*|\*|\?|[^*?]+", glob):
        out += {"**/": "(?:.*/)?", "**": ".*", "*": "[^/]*", "?": "[^/]"}.get(tok) or re.escape(tok)
    return re.compile(out + r"(?:/.*)?\Z")   # una carpeta incluye lo que contiene

def touches(glob, path):
    if glob_re(glob).match(path):
        return True
    fixed = re.split(r"[*?]", glob)[0]       # se pregunto por una carpeta que contiene la ruta
    return fixed.startswith(path + "/")

def repo_files():
    r = subprocess.run(["git", "-c", "core.quotePath=false", "ls-files", "-co", "--exclude-standard"],
                       capture_output=True)
    if r.returncode:
        return None
    return [f for f in r.stdout.decode("utf-8", "replace").splitlines() if os.path.lexists(f)]

def missing(entries):
    files = repo_files() if entries else None
    if files is None:
        return []
    out = []
    for n, _, _, paths, _ in entries:
        gone = [p for p in paths if p != "*" and not any(map(glob_re(clean(p)).match, files))]
        if gone:
            out.append((n, gone))
    return out

lines, entries, broken = load()

if cmd == "find":
    if not args:
        die("uso: find <ruta|palabra> [...]")
    paths, words = [], []
    for a in args:
        for t in a.split():
            t = clean(re.sub(r":\d+(?:-\d+)?$", "", t))
            if "/" in t or os.path.exists(t):
                paths.append(t)
            else:
                words += [w for w in re.findall(r"\w+", norm(t)) if len(w) > 2 and w not in STOP]
    # Singular y plural cuentan como la misma palabra.
    words = {re.sub(r"(?<=\w{3})(?:es|s)$", "", w) for w in words}
    found = []
    for e in entries:
        n, _, ticket, globs, text = e
        real = [clean(g) for g in globs if g != "*"]
        score = 100 * any(touches(g, p) for g in real for p in paths)
        hay = norm(ticket + " " + text)
        score += 10 * sum(bool(re.search(r"\b" + re.escape(w), hay)) for w in words)
        if "*" in globs:
            score += 1
        if score:
            found.append((-score, -n, e))
    found.sort(key=lambda x: x[:2])
    if not found:
        print("MEMORIA: nada sobre esto")
        sys.exit(0)
    shown = [e for _, _, e in found[:MAX_FOUND]]
    stale = {n for n, _ in missing(shown)}
    for n, kind, ticket, globs, text in shown:
        mark = " (OJO: ruta que ya no existe)" if n in stale else ""
        print("%d: %s | %s | %s | %s%s" % (n, kind, ticket, ", ".join(globs), text, mark))
    if len(found) > MAX_FOUND:
        print("MEMORIA: %d mas; afina la busqueda" % (len(found) - MAX_FOUND))

elif cmd == "add":
    if len(args) != 4:
        die("uso: add <tipo> <id> <rutas> <texto>  (pon rutas y texto entre comillas)")
    kind, ticket, where, text = [" ".join(a.split()) for a in args]
    kind = norm(kind)
    if kind not in TYPES:
        die("tipo invalido: usa " + ", ".join(TYPES))
    if not re.match(r"[\w.-]+\Z", ticket):
        die("id invalido (usa letras, numeros, . _ -)")
    globs = [clean(p) for p in where.split(",") if clean(p)]
    if not globs or "|" in where:
        die("faltan las rutas (o '*' si aplica a todo el repo)")
    if any(p.startswith(("/", "../")) or re.match(r"[A-Za-z]:/", p) for p in globs):
        die("las rutas van dentro del repo y relativas a su raiz")
    if not text or len(text) > MAX_TEXT:
        die("el texto va en una linea de 1 a %d caracteres (tiene %d)" % (MAX_TEXT, len(text)))
    if any(norm(e[4]) == norm(text) for e in entries):
        print("MEMORIA: ya estaba guardado"); sys.exit(0)
    if sum(e[2] == ticket for e in entries) >= MAX_PER_TICKET:
        die("%s ya tiene %d recuerdos; borra uno con rm si este importa mas" % (ticket, MAX_PER_TICKET))
    new = "- %s | %s | %s | %s" % (kind, ticket, ", ".join(globs), text)
    save((lines or HEADER.splitlines()) + [new])
    print("MEMORIA: guardado en %s:%d" % (REL, len(lines or HEADER.splitlines()) + 1))
    if subprocess.run(["git", "check-ignore", "-q", REL], capture_output=True).returncode == 0:
        print("AVISO: git ignora %s; no llegara a otros clones hasta que lo quites del .gitignore" % REL)

elif cmd == "rm":
    if len(args) != 1 or not args[0].isdigit():
        die("uso: rm <linea>")
    n = int(args[0])
    if n not in [e[0] for e in entries] + broken:
        die("la linea %d no es un recuerdo" % n)
    print("MEMORIA: borrado " + lines[n - 1])
    save(lines[:n - 1] + lines[n:])

else:
    gone = missing(entries)
    for n in broken:
        print("%s:%d formato invalido (tipo | id | rutas | texto)" % (REL, n))
    for n, paths in gone:
        print("%s:%d ruta que ya no existe: %s" % (REL, n, ", ".join(paths)))
    print("MEMORIA: %d recuerdos, %d por corregir" % (len(entries) + len(broken), len(broken) + len(gone)))
    sys.exit(1 if broken or gone else 0)
PYEOF
