#!/usr/bin/env bash
# state.sh, verify.sh, scan.sh, graph.sh, memory.sh y version.sh contra repos temporales. Las
# herramientas externas (escaneres, graphify, gh, curl) son dobles: aqui se prueba la logica propia.
. "$(dirname "$0")/lib.sh"
S="$PLUGIN/scripts"

# --- state.sh
new_repo "$TMP/state"; cd "$TMP/state" || exit 1
has "state: init crea" "estado creado" "$(bash "$S/state.sh" init T-1 estandar main)"
bash "$S/state.sh" init T-1 rapido main >/dev/null; eq "state: init no sobrescribe" 3 $?
eq "state: conserva el carril" estandar "$(bash "$S/state.sh" get T-1 lane)"
bash "$S/state.sh" set T-1 stage=plan 'note=a=b \n & c'
eq "state: set" plan "$(bash "$S/state.sh" get T-1 stage)"
eq "state: valor literal con = \\ y &" 'a=b \n & c' "$(bash "$S/state.sh" get T-1 note)"
bash "$S/state.sh" log T-1 plan ok claude/sonnet
has "state: show incluye el log" "claude/sonnet.plan.ok" "$(bash "$S/state.sh" show T-1)"
eq "state: latest" T-1 "$(bash "$S/state.sh" latest)"
bash "$S/state.sh" init ../fuera x main 2>/dev/null; eq "state: rechaza id con ruta" 2 $?
bash "$S/state.sh" set T-1 'mal-clave=x' 2>/dev/null; eq "state: rechaza clave invalida" 2 $?
eq "state: queda fuera de git" "" "$(git status --porcelain)"

# --- verify.sh
new_repo "$TMP/verify"; cd "$TMP/verify" || exit 1
bash "$S/verify.sh" >/dev/null; eq "verify: sin proyectos" 3 $?
mkdir -p web api app ios/App.xcodeproj
echo '{"scripts":{"lint":"x","test":"x","build":"x"}}' > web/package.json; touch web/pnpm-lock.yaml
touch api/pom.xml app/pubspec.yaml ios/App.xcodeproj/project.pbxproj
git add . && git commit -qm proyectos
OUT="$(bash "$S/verify.sh" --list --all)"
has "verify: detecta pnpm" '\[web\] pnpm run lint' "$OUT"
has "verify: incluye build" '\[web\] pnpm run build' "$OUT"
has "verify: detecta Maven" '\[api\] mvn -q -B verify' "$OUT"
has "verify: detecta Flutter" '\[app\] flutter test' "$OUT"
has "verify: Xcode se omite con aviso" 'OMITIDO +\[ios\]' "$OUT"
hasnt "verify: --quick quita el build" 'run build' "$(bash "$S/verify.sh" --list --all --quick)"
git checkout -qb feature/x; echo x > web/a.ts; git add . && git commit -qm web
OUT="$(bash "$S/verify.sh" --list)"
has "verify: solo lo tocado" '\[web\]' "$OUT"; hasnt "verify: no lo ajeno" '\[api\]' "$OUT"
mkdir -p .agentflow
printf '# comentario\n. :: true\n' > .agentflow/verify.conf
OUT="$(bash "$S/verify.sh")"; eq "verify: pasa sale 0" 0 $?
has "verify: resultado pasa" 'RESULTADO: pasa' "$OUT"
printf '. :: true\nweb :: echo detalle-del-error; exit 7\n' > .agentflow/verify.conf
OUT="$(bash "$S/verify.sh")"; eq "verify: falla sale 1" 1 $?
has "verify: muestra la cola del log" '\| detalle-del-error' "$OUT"

# --- scan.sh
new_repo "$TMP/scan"; cd "$TMP/scan" || exit 1
B="$TMP/scanners"
for t in gitleaks semgrep trivy; do stub "$B" "$t" 'echo "$(basename "$0") $*" >> "$CALLS"'; done
export CALLS="$TMP/calls"
OUT="$(PATH="$B:$PATH" bash "$S/scan.sh")"; eq "scan: limpio sale 0" 0 $?
has "scan: resultado limpio" 'RESULTADO: limpio' "$OUT"
git checkout -qb feature/x; git commit -q --allow-empty -m cambio; : > "$CALLS"
PATH="$B:$PATH" bash "$S/scan.sh" main >/dev/null
has "scan: gitleaks solo mira los commits del cambio" 'log-opts=main\.\.HEAD' "$(cat "$CALLS")"
stub "$B" semgrep 'echo hallazgo-x; exit 1'
OUT="$(PATH="$B:$PATH" bash "$S/scan.sh")"; eq "scan: hallazgo sale 1" 1 $?
has "scan: muestra el hallazgo" '\| hallazgo-x' "$OUT"
# Un escaner ausente nunca cuenta como limpio.
mkdir "$TMP/min"; for t in bash git dirname mkdir tail sed grep; do ln -s "$(command -v "$t")" "$TMP/min/$t"; done
OUT="$(PATH="$TMP/min" bash "$S/scan.sh")"; eq "scan: ausentes sale 3" 3 $?
has "scan: reporta el ausente" 'AUSENTE +trivy' "$OUT"

# --- graph.sh
new_repo "$TMP/graph"; cd "$TMP/graph" || exit 1
PATH="$TMP/min" bash "$S/graph.sh" >/dev/null; eq "graph: sin graphify sale 4" 4 $?
G="$TMP/graphify"
stub "$G" graphify 'mkdir -p graphify-out; echo "{\"nodes\":[1,2]}" > graphify-out/graph.json'
has "graph: construye" 'construido — 2 nodos' "$(PATH="$G:$PATH" bash "$S/graph.sh")"
has "graph: al dia sin cambios" 'al dia' "$(PATH="$G:$PATH" bash "$S/graph.sh")"
echo x > nuevo.txt
has "graph: actualiza tras un cambio" 'actualizado' "$(PATH="$G:$PATH" bash "$S/graph.sh")"
stub "$G" graphify 'exit 1'; git add . && git commit -qm nuevo
PATH="$G:$PATH" bash "$S/graph.sh" >/dev/null; eq "graph: fallo sale 1" 1 $?

# --- memory.sh
new_repo "$TMP/memory"; cd "$TMP/memory" || exit 1
M="$S/memory.sh"
mkdir -p src/pagos 'src/app/[id]' src/otro; touch src/pagos/Refund.java 'src/app/[id]/page.tsx' src/otro/a.ts
git add . && git commit -qm codigo
has "memory: sin archivo no falla" 'nada sobre esto' "$(bash "$M" find src/pagos)"
bash "$M" add decisión ABC-12 'src/pagos/**' 'Los reembolsos son totales: contabilidad no concilia parciales' >/dev/null
eq "memory: add sale 0" 0 $?
bash "$M" add aprendizaje ABC-13 'src/app/[id]/page.tsx' 'La página usa caché' >/dev/null
bash "$M" add convencion ABC-14 '*' 'Fechas en UTC' >/dev/null
OUT="$(bash "$M" find ./src/pagos/Refund.java:12)"
has "memory: find por archivo" '^3: decision .*ABC-12' "$OUT"
has "memory: lo global siempre aplica" 'ABC-14' "$OUT"; hasnt "memory: no lo ajeno" 'ABC-13' "$OUT"
has "memory: find por ruta absoluta" 'ABC-12' "$(bash "$M" find "$PWD/src/pagos/Refund.java")"
has "memory: find por carpeta que lo contiene" 'ABC-12' "$(bash "$M" find src/)"
hasnt "memory: prefijo parecido no cuenta" 'ABC-12' "$(bash "$M" find src/pagos2/x.java)"
has "memory: corchetes literales" 'ABC-13' "$(bash "$M" find 'src/app/[id]/page.tsx')"
has "memory: palabra sin acento y en plural" 'ABC-13' "$(bash "$M" find 'paginas del sitio')"
has "memory: funciona desde una subcarpeta" 'ABC-12' "$(cd src && bash "$M" find reembolso)"
has "memory: no duplica" 'ya estaba' "$(bash "$M" add decision ABC-20 '*' 'fechas en utc')"
for caso in "nota X-1 * t" "decision ../x * t" "decision X-1 ../fuera t" "decision X-1 /etc t" "decision X-1 *"; do
  set -f; # shellcheck disable=SC2086
  bash "$M" add $caso 2>/dev/null; eq "memory: rechaza «${caso}»" 2 $?; set +f
done
bash "$M" add decision X-1 '*' "$(printf '%0301d' 0)" 2>/dev/null; eq "memory: rechaza texto largo" 2 $?
bash "$M" add decision X-2 '*' 'dos
lineas | y barra' >/dev/null
has "memory: una linea por recuerdo" 'dos lineas \| y barra$' "$(bash "$M" find X-2)"
bash "$M" add decision X-2 '*' dos >/dev/null; bash "$M" add decision X-2 '*' tres >/dev/null
bash "$M" add decision X-2 '*' cuatro 2>/dev/null; eq "memory: tope por ticket" 2 $?
bash "$M" check >/dev/null; eq "memory: check limpio" 0 $?
git rm -q src/pagos/Refund.java
has "memory: find avisa de ruta borrada" 'ABC-12.*OJO' "$(bash "$M" find reembolsos)"
echo '- roto' >> .agentflow/memory.md
OUT="$(bash "$M" check)"; eq "memory: check con problemas sale 1" 1 $?
has "memory: check dice cuales" 'memory.md:3 ruta que ya no existe' "$OUT"; has "memory: check formato" 'formato invalido' "$OUT"
bash "$M" rm 1 2>/dev/null; eq "memory: rm no borra el titulo" 2 $?
bash "$M" rm 3 >/dev/null; hasnt "memory: rm borra" 'ABC-12' "$(cat .agentflow/memory.md)"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do bash "$M" add decision "N-$i" 'src/otro/**' "regla $i" >/dev/null; done
OUT="$(bash "$M" find src/otro/a.ts)"; eq "memory: maximo 10 y aviso" 11 "$(wc -l <<< "$OUT" | tr -d ' ')"
has "memory: primero lo mas reciente" 'N-12' "$(head -n 1 <<< "$OUT")"
has "memory: git la ve" 'agentflow/' "$(git status --porcelain)"
echo .agentflow/ > .gitignore
has "memory: avisa si git la ignora" 'AVISO: git ignora' "$(bash "$M" add decision Z-1 '*' zeta)"

# --- version.sh (gh falla y curl responde segun $REMOTE)
new_repo "$TMP/version"; cd "$TMP/version" || exit 1
N="$TMP/net"; stub "$N" gh 'exit 1'
stub "$N" curl 'case "$*" in *plugin.json*) [ -n "${REMOTE:-}" ] && echo "\"version\": \"$REMOTE\"" ;; *) exit 22 ;; esac'
LOCAL="$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$PLUGIN/.claude-plugin/plugin.json")"
REMOTE="$LOCAL" PATH="$N:$PATH" bash "$S/version.sh" >/dev/null; eq "version: al dia sale 0" 0 $?
REMOTE=99.0.0 PATH="$N:$PATH" bash "$S/version.sh" >/dev/null; eq "version: desactualizado sale 1" 1 $?
PATH="$N:$PATH" bash "$S/version.sh" >/dev/null; eq "version: sin red sale 2" 2 $?
finish
