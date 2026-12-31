# Estrategia del flujo

## El problema que resuelve
La versión anterior corría siempre siete agentes en secuencia, todos con el mismo
modelo, compartiendo una sola sesión. Eso costaba de más en los cambios chicos y
no daba mejor código en los grandes. Esta versión parte de tres ideas.

## 1. El proceso depende del riesgo
Un cambio de texto no necesita plan, revisor ni auditor de seguridad; una migración
de datos sí. `/eng-flow` hace un triage y elige carril:

- **rápido** — la sesión principal hace el cambio. Un subagente cuesta más en
  arranque de lo que ahorra en una tarea de tres archivos.
- **estándar** — plan, implementación por subtasks, verificación, revisión, escáneres. Sin gate humano intermedio.
- **profundo** — igual, con aprobación humana del diseño, modelos más capaces en
  plan y revisión, y una revisión de seguridad dedicada.

Si un carril descubre que subestimó la tarea, sube al siguiente. Nunca baja solo.

## 2. El modelo depende del razonamiento que pide la etapa
| Tipo de trabajo | Modelo | Por qué |
|---|---|---|
| Buscar, leer, correr herramientas, resumir salidas | haiku | Es mecánico y es donde más tokens se leen. |
| Implementar, probar, revisar un cambio normal | sonnet | La mejor relación entre calidad de código y costo. |
| Diseñar o juzgar un cambio de riesgo alto; subtasks difíciles | opus | Un error aquí se paga en todo lo que sigue. |

Cada agente declara su modelo por defecto y el comando lo sube a opus en el carril
profundo. Gastar opus en correr pruebas no mejora nada; ahorrarlo en el diseño de
una migración sale caro.

## 3. Lo que una herramienta puede decidir no lo decide un modelo
Lint, tipos, pruebas, build y escáneres los corre un script (`verify.sh`, `scan.sh`)
que imprime una línea por paso y solo en los fallos agrega la cola del log. El
modelo ve los errores, no miles de líneas de salida limpia. Un paso omitido o un
escáner ausente se reporta como incompleto; nunca cuenta como aprobado.

## 4. Un mapa del código en lugar de leer archivos
Buscar dónde vive algo y quién lo usa es la mayor parte de lo que lee un agente.
graphify extrae del AST un grafo de símbolos y relaciones en un segundo, sin LLM.
`graph.sh` lo pone al día antes de cada tarea (solo reextrae lo que cambió), y los
agentes lo consultan con un tope de tokens antes de abrir archivos. También mejora
la calidad: `graphify affected` muestra a planner y reviewer qué depende de lo que se
cambia, que es donde aparecen las regresiones.

Si además está token-goat, se reparten papeles: token-goat lee fragmentos
(`read archivo::Símbolo`, `outline`) y graphify responde relaciones. Dos sistemas
sugiriendo lo mismo compiten y el agente termina ignorando a ambos.

graphify es obligatorio: sin grafo el flujo se detiene, porque un agente sin mapa
de dependencias planea y revisa a ciegas. token-goat es opcional; sin él se lee con
Read acotado. Los dos orientan; el código se confirma leyendo el fragmento exacto.

## 5. Contra la alucinación: lo que se afirma, se vio
- Un resultado vacío de un índice o un grafo no prueba que algo no exista: los
  parsers fallan (Kotlin, Dart y Swift salen incompletos). Se confirma con Grep.
- `scout` y `planner` solo afirman rutas y símbolos que vieron en la sesión; lo
  demás va marcado como sin confirmar o como pregunta.
- `coder` no usa de memoria una API de una dependencia: confirma que existe en la
  versión instalada antes de llamarla.
- `reviewer` solo bloquea con una falla reproducible, y el planner no inventa reglas de negocio.
- Lint, tipos, pruebas y build los dictamina una herramienta, no el modelo.

## Reglas de contexto
- **Cada subagente arranca limpio.** No hereda la conversación: recibe la ruta del plan, la subtask y la base.
- **Se pasan rutas, no contenido.** El plan vive en `.agentflow/plans/<id>.md` y el
  código en git. Nada se recorta ni se copia de mensaje en mensaje.
- **Respuestas con tope de líneas** y formato fijo, con el veredicto en la primera línea.
- **Los skills se cargan por stack.** Solo su descripción está siempre en contexto;
  el cuerpo se carga cuando el agente va a tocar ese tipo de archivo.
- **`context.md` es corto** (máximo 120 líneas) y solo tiene hechos del proyecto.

## Memoria entre tickets
- **Qué es.** `.agentflow/memory.md`, una línea por recuerdo (`tipo | ticket | rutas | qué y por
  qué`): decisiones, convenciones y aprendizajes que el código no dice. `context.md` describe
  cómo es el proyecto hoy; la memoria, por qué, y qué ya se respondió.
- **Por qué un archivo y no graphify.** `graphify-out/` es local y queda fuera de git, y su
  memoria (`save-result`) no aparece en `graphify query`. El archivo viaja con el repo y se
  corrige en el PR. graphify aporta las rutas: qué depende de lo que se toca.
- **Se lee por ruta, no entera.** `memory.sh find` devuelve máximo 10 líneas, sin LLM. Consulta
  solo el `planner`, que copia al plan lo que aplica; los demás ya leen el plan.
- **Se escribe poco.** Máximo tres por ticket y normalmente cero o uno: una memoria llena de
  resúmenes cuesta tokens y esconde lo útil. Un fallo de la memoria no detiene el flujo.

## Qué sube la calidad del código
- **El plan es el contrato.** Cada subtask dice qué archivos toca, qué debe cumplir
  y qué pruebas lo demuestran. El coder no adivina y el revisor tiene contra qué comparar.
- **Las pruebas se escriben con el código**, por quien entiende el cambio, y la
  verificación corre antes de entregar cada subtask.
- **Se implementan todas las subtasks**, una por invocación, cada una con contexto limpio.
- **La revisión es independiente** y solo bloquea con una falla concreta y reproducible.
- **Los skills son listas de control por stack**: los errores que de verdad aparecen
  en React, Flutter, Swift, Compose y Spring, no convenciones genéricas.
- **Los huecos de negocio detienen el flujo.** El planner no inventa reglas: pregunta.

## Loops y cuándo se detiene
| Loop | Máximo | Al agotarse |
|---|---|---|
| Verificación → coder | 2 | Se detiene y reporta el error |
| Revisión → coder | 2 | Se detiene y reporta los bloqueantes |
| Seguridad → coder | 2 | Se detiene; seguridad nunca se aprueba por agotamiento |

## Relevo entre modelos y runtimes
El flujo debe poder cortarse en cualquier punto (límite de uso) y continuar con otro
modelo, incluso en Antigravity. Eso exige que nada importante viva solo en la memoria
del orquestador:
- **Estado en un archivo plano** (`.agentflow/state/<id>.state`, `clave=valor`): carril,
  etapa, subtasks hechas, contadores de loops, gate de diseño y último veredicto. Lo
  escribe `state.sh`, no el modelo a mano. Más un `.log` que registra qué modelo corrió cada etapa.
- **Git es la verdad.** El `coder` hace commits `wip(...)` por bloque coherente; `/eng-resume`
  compara el estado con los commits y gana git.
- **Una sola fuente.** Los agentes, comandos y skills se escriben una vez; `sync-antigravity.sh`
  los traduce (herramientas, `model`→`flash|pro`, `$ARGUMENTS`) en vez de mantener una copia.
- **Un modelo menor no aprueba lo que no puede juzgar**: en el carril profundo, diseño,
  revisión o seguridad hechos por un modelo de menor nivel se marcan para revisión humana.
- El hook de seguridad y los hooks del proyecto viajan: `security-check.sh` entiende ambos
  formatos y `claude-hook-adapter.sh` ejecuta hooks de Claude tal cual en Antigravity.
Ver `docs/ANTIGRAVITY.md`.

## Guardrails del propio sistema
- Mínimo privilegio: `scout`, `reviewer` y `guardian` no editan; `verifier` solo ejecuta.
- El hook `PreToolUse` bloquea `rm` recursivo sobre la raíz o el home, descarga y
  ejecución directa, force-push a ramas principales o sin rama explícita, y el acceso a archivos de secretos.
- El trabajo va en `feature/<id>` y termina en un PR en borrador. El merge es humano.

## Extender
Un stack nuevo es una carpeta en `skills/` con su `SKILL.md`, una línea en la lista
de skills de `coder` y `reviewer`, y un caso en `detect()` de `verify.sh`.
