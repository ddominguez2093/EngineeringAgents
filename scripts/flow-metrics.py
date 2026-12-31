#!/usr/bin/env python3
"""Mide corridas de /eng-flow a partir de los transcripts locales de Claude Code.

Solo lee ~/.claude/projects; no usa red ni modelo. La salida son números, nombres de
agente, ids de tarea y, con --detalle, rutas de archivo: nunca prompts ni código.

  flow-metrics.py [--dias N] [--repo TEXTO] [--sesiones] [--detalle] [--json]

--sesiones mide sesiones completas, con o sin /eng-flow.

Costo: equivalente a precio de lista de la API (dic. 2026); con un plan no es tu
factura, sirve para comparar. Tiempo activo: descuenta la espera de tus mensajes y
respuestas, pero no la de los permisos, que el transcript no distingue de una
herramienta lenta; por eso los huecos de más de 10 min se muestran aparte.
"""
import argparse
import collections
import datetime as dt
import glob
import json
import os
import re
import statistics

# $/MTok: entrada, lectura de caché, salida. Escritura de caché: 1.25x (5 min) o 2x (1 h).
PRICES = [
    ("opus-5-6", 4, .20, 20), ("opus-5-5", 4, .20, 20), ("opus", 5, .50, 25),
    ("sonnet-5-6", 2, .10, 10), ("sonnet-5-5", 2, .10, 10), ("sonnet-5", 2, .20, 10),
    ("sonnet", 3, .30, 15), ("haiku-5-5", .10, .01, .50), ("haiku", 1, .10, 5),
]
CMD = re.compile(r"<command-name>/?(?:[\w-]+:)?(eng-flow-lite|eng-flow|eng-resume)</command-name>")
ANYCMD = re.compile(r"<command-name>/?([\w:-]+)</command-name>")
ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.S)
OLD_AGENTS = {"analyst", "architect", "architect-reviewer", "dev-tester", "librarian"}
VERIFY = re.compile(r"verify\.sh(?!.*--list)")
TESTS = re.compile(r"(flutter test|gradlew?\b.*[tT]est|gradlew?\b.*check|mvnw?\b.*(verify|test)|"
                   r"(npm|pnpm|yarn)( run)? test|xcodebuild.*test|swift test|vitest|jest|pytest)")
EDITS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}


def load(path):
    rows = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if isinstance(r, dict) and r.get("timestamp"):
                try:
                    r["_t"] = dt.datetime.fromisoformat(r["timestamp"].replace("Z", "+00:00"))
                except ValueError:
                    continue
                rows.append(r)
    rows.sort(key=lambda r: r["_t"])
    return rows


def blocks(r):
    c = (r.get("message") or {}).get("content")
    if isinstance(c, str):
        return [{"type": "text", "text": c}]
    return [b for b in c or [] if isinstance(b, dict)]


def text(r):
    return "\n".join(b.get("text") or "" for b in blocks(r) if b.get("type") == "text")


def is_human(r):
    if r.get("type") != "user" or r.get("isMeta") or r.get("isSidechain"):
        return False
    if any(b.get("type") == "tool_result" for b in blocks(r)):
        return False
    t = text(r).lstrip()
    return bool(t) and not t.startswith(("<task-notification>", "<local-command", "<system-reminder>"))


def usage(rows):
    """Una respuesta ocupa varias líneas con el mismo message.id: se cuenta una vez."""
    seen = {}
    for r in rows:
        m = r.get("message") or {}
        if r.get("type") == "assistant" and m.get("usage") and m.get("model") != "<synthetic>":
            seen[m.get("id") or r.get("uuid")] = m
    s = collections.Counter()
    models, unpriced = set(), set()
    for m in seen.values():
        u, model = m["usage"], m.get("model") or "?"
        i, cr = u.get("input_tokens") or 0, u.get("cache_read_input_tokens") or 0
        cw, o = u.get("cache_creation_input_tokens") or 0, u.get("output_tokens") or 0
        h1 = (u.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0
        s.update(turnos=1, entrada=i, cache_r=cr, cache_w=cw, salida=o)
        models.add(model)
        p = next((p for p in PRICES if p[0] in model), None)
        if not p:
            unpriced.add(model)
            continue
        k = 5 if p[0] == "haiku-5-5" and i + cr + cw > 100_000 else 1
        s["usd"] += k * (i * p[1] + cr * p[2] + ((cw - h1) * 1.25 + h1 * 2) * p[1] + o * p[3]) / 1e6
    return s, models, unpriced


def tools(rows):
    return [(r["_t"], b.get("name"), b.get("input") or {}, b.get("id"))
            for r in rows if r.get("type") == "assistant"
            for b in blocks(r) if b.get("type") == "tool_use"]


def gaps(rows):
    """Huecos en segundos entre mensajes, sin la espera de una respuesta tuya.

    Solo mira user/assistant: al volver tú se escriben antes filas de otros tipos
    (queue-operation...) que harían pasar la espera por trabajo.
    """
    rows = [r for r in rows if r.get("type") in ("user", "assistant")]
    asks = {i for _, n, _, i in tools(rows) if n in ("AskUserQuestion", "ExitPlanMode")}
    for a, b in zip(rows, rows[1:]):
        if not is_human(b) and not any(x.get("tool_use_id") in asks for x in blocks(b)):
            yield (b["_t"] - a["_t"]).total_seconds()


def active_seconds(rows):
    return sum(gaps(rows))


def median_context(rows):
    seen = {}
    for r in rows:
        m = r.get("message") or {}
        u = m.get("usage")
        if r.get("type") == "assistant" and u and m.get("model") != "<synthetic>":
            seen[m.get("id") or r.get("uuid")] = sum(u.get(k) or 0 for k in (
                "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
    return int(statistics.median(seen.values())) if seen else 0


def subagents(session_path):
    """[(agent_id, filas, tipo)] de una sesión; admite el formato con y sin carpeta."""
    base, folder = session_path[:-6], os.path.dirname(session_path)
    sid = os.path.basename(base)
    paths = glob.glob(os.path.join(glob.escape(base), "subagents", "**", "agent-*.jsonl"), recursive=True)
    out = []
    for p in paths or glob.glob(os.path.join(glob.escape(folder), "agent-*.jsonl")):
        rows = load(p)
        if not rows or rows[0].get("sessionId", sid) != sid:
            continue
        kind = None
        try:
            with open(p[:-6] + ".meta.json", encoding="utf-8") as f:
                kind = json.load(f).get("agentType")
        except (OSError, ValueError, AttributeError):
            pass
        out.append((os.path.basename(p)[6:-6], rows, kind))
    return out


def type_from_parent(rows):
    call = {i: inp.get("subagent_type") for _, n, inp, i in tools(rows) if n in ("Agent", "Task")}
    out = {}
    for r in rows:
        res = r.get("toolUseResult")
        if isinstance(res, dict) and res.get("agentId"):
            for b in blocks(r):
                if b.get("type") == "tool_result" and call.get(b.get("tool_use_id")):
                    out[res["agentId"]] = call[b["tool_use_id"]]
    return out


def measure(rows, subs, cmd, arg):
    types = type_from_parent(rows)
    stages = collections.defaultdict(collections.Counter)
    readers, warn = collections.defaultdict(list), set()
    verify = tests = state = 0
    models = collections.defaultdict(set)
    for name, rr in [("(sesión principal)", rows)] + [
            ((k or types.get(i) or "?").split(":")[-1], r) for i, r, k in subs]:
        u, ms, bad = usage(rr)
        s = stages[name]
        s.update(u)
        s["veces"] += 1
        s["seg"] += active_seconds(rr)
        models[name] |= ms
        warn |= bad
        calls = tools(rr)
        s["herramientas"] += len(calls)
        first = next((n for n, c in enumerate(calls) if c[1] in EDITS), None)
        if name == "coder" and first is not None:
            s["antes_de_editar"] += first
            s["con_edicion"] += 1
        read = set()
        for _, n, inp, _ in calls:
            if n == "Read" and inp.get("file_path"):
                read.add(inp["file_path"])
            if n == "Bash":
                c = str(inp.get("command", ""))
                verify += bool(VERIFY.search(c))
                tests += bool(TESTS.search(c)) and not VERIFY.search(c)
                state += c.count("state.sh")
        for p in read:
            readers[p].append(name)
    total = sum(stages.values(), collections.Counter())
    names = set(stages)
    old = names & OLD_AGENTS
    new = names & {"planner", "scout", "verifier", "reviewer"}
    flow = "anterior (7 agentes)" if old or cmd == "eng-flow-lite" else "carriles (2.x)" if new else "sin subagentes"
    if old and new:
        flow = "¡MEZCLA de versiones!"
    subtasks = {m for r in rows for b in blocks(r) if b.get("type") == "tool_use"
                and str((b.get("input") or {}).get("subagent_type", "")).split(":")[-1] == "coder"
                for m in re.findall(r"(?:subtask|subtarea)\W{0,3}(\d+)", str(b["input"].get("prompt", "")), re.I)[:1]}
    return dict(
        id=(arg.split() or ["(sin id)"])[-1][:24] if len(arg.split()) <= 2 else "(descripción)",
        comando=cmd, inicio=rows[0]["_t"].isoformat(), flujo=flow,
        activo_min=round(active_seconds(rows) / 60, 1),
        pausas_min=round(sum(g for g in gaps(rows) if g > 600) / 60, 1),
        contexto_mediano=median_context(rows),
        reloj_min=round((rows[-1]["_t"] - rows[0]["_t"]).total_seconds() / 60, 1),
        usd=round(total["usd"], 3), turnos=total["turnos"],
        tokens={k: total[k] for k in ("entrada", "cache_w", "cache_r", "salida")},
        verify=verify, pruebas_directas=tests, llamadas_state=state,
        coder_veces=stages["coder"]["veces"] if "coder" in stages else 0, subtasks_vistas=len(subtasks),
        relecturas=sum(len(v) - 1 for v in readers.values()),
        etapas={k: dict(v, modelos=sorted(models[k])) for k, v in stages.items()},
        mas_releidos=sorted(((len(v), p) for p, v in readers.items() if len(v) > 1), reverse=True)[:8],
        modelos_sin_precio=sorted(warn))


def runs(path, since, whole=False):
    rows = load(path)
    if whole:
        if rows and rows[-1]["_t"] >= since and usage(rows)[0]["turnos"]:
            cwd = next((r["cwd"] for r in rows if r.get("cwd")), "?")
            yield dict(measure(rows, subagents(path), "sesión", os.path.basename(path)[:8]), proyecto=os.path.basename(cwd))
        return
    marks = []
    for i, r in enumerate(rows):
        if r.get("type") == "user" and not r.get("isSidechain"):
            t = text(r)
            m = CMD.search(t)
            if m:
                a = ARGS.search(t)
                marks.append((i, m.group(1), a.group(1).strip() if a else ""))
            elif ANYCMD.search(t) and marks and marks[-1][1]:
                if ANYCMD.search(t).group(1).split(":")[-1] == "clear":
                    marks.append((i, None, ""))
    if not marks:
        return
    subs = subagents(path)
    for n, (i, cmd, arg) in enumerate(marks):
        end = marks[n + 1][0] if n + 1 < len(marks) else len(rows)
        if not cmd or rows[i]["_t"] < since:
            continue
        t0, t1 = rows[i]["_t"], rows[end]["_t"] if end < len(rows) else None
        mine = [s for s in subs if s[1][0]["_t"] >= t0 and (t1 is None or s[1][0]["_t"] < t1)]
        yield dict(measure(rows[i:end], mine, cmd, arg),
                   proyecto=os.path.basename(rows[i].get("cwd") or "?"))


def show(r, detail):
    t = r["tokens"]
    print(f"\n{r['proyecto']} · /{r['comando']} {r['id']} · {r['inicio'][:16]} UTC · flujo {r['flujo']}")
    print(f"  {r['activo_min']} min activos ({r['pausas_min']} en huecos de más de 10 min; {r['reloj_min']} de reloj) · US${r['usd']:.2f} equiv. · "
          f"{r['turnos']} turnos · salida {t['salida']:,} · caché escrita {t['cache_w']:,} · leída {t['cache_r']:,}")
    print(f"  contexto por turno (mediana) {r['contexto_mediano']:,} tokens")
    print(f"  verify.sh {r['verify']} · pruebas directas {r['pruebas_directas']} · state.sh {r['llamadas_state']} · "
          f"coder {r['coder_veces']} veces para {r['subtasks_vistas'] or '?'} subtasks · {r['relecturas']} relecturas entre agentes")
    print(f"  {'etapa':<20}{'veces':>6}{'turnos':>8}{'min':>7}{'salida':>10}{'caché esc.':>12}{'US$':>8}{'%':>5}  modelo")
    for k, s in sorted(r["etapas"].items(), key=lambda x: -x[1].get("usd", 0)):
        pct = 100 * s.get("usd", 0) / r["usd"] if r["usd"] else 0
        print(f"  {k:<20}{s['veces']:>6}{s.get('turnos', 0):>8}{s.get('seg', 0) / 60:>7.1f}{s.get('salida', 0):>10,}"
              f"{s.get('cache_w', 0):>12,}{s.get('usd', 0):>8.2f}{pct:>5.0f}  {', '.join(s['modelos'])}")
        if s.get("con_edicion"):
            print(f"  {'':<20}  {s['antes_de_editar'] / s['con_edicion']:.0f} herramientas antes de la primera edición (promedio)")
    if r["modelos_sin_precio"]:
        print("  AVISO: sin precio, costo incompleto:", ", ".join(r["modelos_sin_precio"]))
    if detail:
        for n, p in r["mas_releidos"]:
            print(f"    leído por {n} agentes: {p}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dias", type=int, default=30)
    ap.add_argument("--repo", default="", help="solo proyectos cuya ruta contenga este texto")
    ap.add_argument("--detalle", action="store_true", help="incluye rutas de los archivos más releídos")
    ap.add_argument("--sesiones", action="store_true", help="mide sesiones completas, no solo /eng-flow")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--dir", default=os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "projects"))
    a = ap.parse_args()
    since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=a.dias)
    out = []
    for p in glob.glob(os.path.join(glob.escape(a.dir), "*", "*.jsonl")):
        if os.path.basename(p).startswith("agent-") or a.repo.lower() not in p.lower():
            continue
        if os.path.getmtime(p) >= since.timestamp():
            out += runs(p, since, a.sesiones)
    out.sort(key=lambda r: r["inicio"])
    if a.json:
        for r in out:
            if not a.detalle:
                r.pop("mas_releidos")
        print(json.dumps(out, ensure_ascii=False, indent=1))
        return
    if not out:
        print(f"Sin corridas de /eng-flow en {a.dir} (últimos {a.dias} días).")
    for r in out:
        show(r, a.detalle)
    if len(out) > 1:
        mid = lambda k: statistics.median(r[k] for r in out)
        print(f"\n{len(out)} corridas · mediana: {mid('activo_min'):.1f} min activos, US${mid('usd'):.2f} equiv., {mid('turnos'):.0f} turnos")


if __name__ == "__main__":
    main()
