# CI, seguridad y revisor de PR

| Workflow | Cuándo corre | Qué hace | Permisos |
|---|---|---|---|
| `ci.yml` | cada PR y push a `main` | `tests/lint.sh` (sintaxis, shellcheck, JSON, frontmatter, actionlint, acciones fijadas a SHA) y las pruebas de scripts y hooks en Linux y macOS | `contents: read` |
| `security.yml` | cada PR | `scan.sh` del plugin: gitleaks, semgrep y trivy sobre el cambio. Falla con hallazgos o si falta un escáner | `contents: read` |
| `pr-review.yml` | PR listo para revisión (no borrador), **solo si lo activas** | Claude revisa con los criterios de `reviewer.md` y `guardian.md` y deja un comentario | leer en el job con IA; `pull-requests: write` solo en el que comenta |

En local, con `jq`, `shellcheck` y `actionlint` instalados: `for t in tests/{lint,hooks,security-check.test,scripts,sync}.sh; do "$t"; done`

## Activar el revisor

Necesitas ser administrador del repo. No hace falta instalar la app de Claude en GitHub.

1. Consigue **una** credencial:
   - `CLAUDE_CODE_OAUTH_TOKEN`: usa tu suscripción de Claude. Se genera con `claude setup-token`.
   - `ANTHROPIC_API_KEY`: se cobra por uso. Se crea en [Claude Console](https://platform.claude.com);
     ponle un límite de gasto.
2. Guárdala con ese mismo nombre en
   [Settings → Secrets and variables → Actions → Secrets](https://github.com/ddominguez2093/EngineeringAgents/settings/secrets/actions).
   Nunca en un archivo, un commit ni un chat.
3. En la pestaña [Variables](https://github.com/ddominguez2093/EngineeringAgents/settings/variables/actions),
   crea `CLAUDE_REVIEW_ENABLED` con el valor `true`.
4. Abre un PR (o marca un borrador como listo). El job «Revisar» debe correr y aparecer un
   comentario «Revisión con IA», que se actualiza con cada push.

Para apagarlo, borra la variable. Si está encendido sin credencial, el job falla con un
mensaje que lo dice. Para que CI y Seguridad sean obligatorios antes del merge, márcalos
como *required* en Settings → Rules; el revisor no debería serlo.

## Límites
- **Forks:** el revisor no corre en PRs de forks, porque GitHub no les entrega secretos. CI y
  Seguridad sí. No lo cambies a `pull_request_target`: expondría la credencial a código ajeno.
- **Quien puede escribir en el repo puede usar el secreto**, porque un PR puede modificar el
  workflow que corre. Da acceso de escritura solo a personas de confianza.
- El código del PR es texto no confiable para el modelo. Por eso ese job solo puede leer
  archivos (sin Bash, sin escritura en GitHub), y los criterios salen de la rama base.
- Del mismo modo, un PR puede modificar `scan.sh` o `tests/`: revisa con cuidado los que lo hagan.
- El revisor opina; no aprueba ni bloquea. No sustituye al `guardian` del carril profundo.
- Las versiones y sus SHA se actualizan a mano: cambia los dos a la vez.

## Por qué no se restauró el workflow anterior
`flutter-multiplatform.yml` compilaba una app Flutter en cuatro plataformas para una migración
desde iOS. Este repo nunca tuvo esa app. Falló en sus cuatro corridas y se quitó en `895a510`
junto con el resto del material de esa migración.
