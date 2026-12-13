#!/usr/bin/env bash
# Despliegue Blue-Green del backend en Render (KAN-8) y rollback (KAN-11).
#
# Uso:
#   scripts/blue_green.sh active                -> imprime el color activo (blue|green)
#   scripts/blue_green.sh deploy  <sha>         -> despliega <sha> en el color inactivo y pasa el tráfico
#   scripts/blue_green.sh switch  <color>       -> pasa el tráfico a <color> (se usa en el rollback)
#   scripts/blue_green.sh status                -> estado de router, blue y green (monitoreo)
#
# Variables requeridas:
#   RENDER_API_KEY, RENDER_SERVICE_ID_BLUE, RENDER_SERVICE_ID_GREEN, RENDER_SERVICE_ID_ROUTER
#   BLUE_URL, GREEN_URL, ROUTER_URL   (sin barra final, p. ej. https://eficacia-backend-blue.onrender.com)
set -euo pipefail

API="${RENDER_API_URL:-https://api.render.com/v1}"
HEALTH_PATH="/api/health/"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
fail() { echo "::error::$*"; exit 1; }

render() { # render <METHOD> <path> [json]  -> imprime el cuerpo; si Render responde error, lo muestra
  local out code
  out=$(curl -sS -X "$1" "$API$2" -w $'\n%{http_code}' \
    -H "Authorization: Bearer $RENDER_API_KEY" \
    -H "Accept: application/json" -H "Content-Type: application/json" \
    ${3:+--data "$3"}) || { echo "::error::No se pudo conectar con la API de Render ($1 $2)" >&2; return 1; }
  code="${out##*$'\n'}"; out="${out%$'\n'*}"
  if [ "$code" -ge 400 ]; then
    echo "::error::Render API respondió HTTP $code en $1 $2: $out" >&2
    return 1
  fi
  printf '%s' "$out"
}

service_id() { case "$1" in
  blue) echo "$RENDER_SERVICE_ID_BLUE" ;; green) echo "$RENDER_SERVICE_ID_GREEN" ;;
  router) echo "$RENDER_SERVICE_ID_ROUTER" ;; *) fail "Color desconocido: $1" ;; esac; }

service_url() { case "$1" in
  blue) echo "$BLUE_URL" ;; green) echo "$GREEN_URL" ;; router) echo "$ROUTER_URL" ;;
  *) fail "Color desconocido: $1" ;; esac; }

other() { [ "$1" = "blue" ] && echo green || echo blue; }

# GET con reintentos: los servicios gratis de Render se duermen y tardan ~1 min en despertar.
fetch() { curl -fsS --retry 6 --retry-delay 10 --retry-all-errors --max-time 60 "$1"; }

active_color() {
  local color
  color=$(fetch "$ROUTER_URL/router/status" | jq -r '.active_color')
  [[ "$color" =~ ^(blue|green)$ ]] || fail "El router no reporta un color válido (recibido: $color)"
  echo "$color"
}

# Lanza un deploy por API y espera a que quede "live".
deploy_service() { # deploy_service <servicio> [sha]
  local sid body deploy_id status
  sid=$(service_id "$1")
  body='{}'; [ -n "${2:-}" ] && body="{\"commitId\":\"$2\"}"
  if ! deploy_id=$(render POST "/services/$sid/deploys" "$body" | jq -er '.id'); then
    [ "$body" = '{}' ] && fail "Render no aceptó el deploy en '$1' (ver el error de arriba)"
    log "Render no aceptó el commit específico; se despliega el último commit de la rama del servicio"
    deploy_id=$(render POST "/services/$sid/deploys" '{}' | jq -er '.id') \
      || fail "Render no aceptó el deploy en '$1' (ver el error de arriba)"
  fi
  log "Deploy $deploy_id lanzado en '$1' ${2:+(commit ${2:0:7})}"
  for _ in $(seq 1 60); do # hasta 20 min
    status=$(render GET "/services/$sid/deploys/$deploy_id" | jq -r '.status')
    case "$status" in
      live) log "Deploy en '$1': live"; return 0 ;;
      *failed|canceled|deactivated) fail "El deploy en '$1' terminó en estado: $status" ;;
      *) log "  '$1': $status ..."; sleep 20 ;;
    esac
  done
  fail "Tiempo agotado esperando el deploy en '$1'"
}

# Espera a que <url>/api/health/ responda ok (y, si se pasa, con el commit esperado).
wait_healthy() { # wait_healthy <url> [sha]
  local body
  for _ in $(seq 1 20); do
    if body=$(curl -fsS --max-time 60 "$1$HEALTH_PATH" 2>/dev/null) \
       && [ "$(jq -r '.status' <<<"$body")" = "ok" ] \
       && { [ -z "${2:-}" ] || [ "$(jq -r '.commit' <<<"$body")" = "$2" ]; }; then
      log "Health OK en $1 -> $body"; return 0
    fi
    log "  esperando health en $1 ... ${body:-sin respuesta}"; sleep 15
  done
  return 1
}

# Pasa el tráfico del router a <color>.
switch_to() { # switch_to <color>
  local rid url
  rid=$(service_id router); url=$(service_url "$1")
  log "Cambiando el router a '$1' ($url)"
  render PUT "/services/$rid/env-vars/ACTIVE_COLOR"   "{\"value\":\"$1\"}"   >/dev/null
  render PUT "/services/$rid/env-vars/ACTIVE_BACKEND" "{\"value\":\"$url\"}" >/dev/null
  deploy_service router
  for _ in $(seq 1 12); do
    [ "$(active_color)" = "$1" ] && { log "El router ya envía el tráfico a '$1'"; return 0; }
    sleep 10
  done
  fail "El router no quedó apuntando a '$1'"
}

cmd_deploy() {
  local sha="${1:?Falta el commit}" live idle
  live=$(active_color); idle=$(other "$live")
  log "Activo: $live | Se despliega en: $idle | Commit: ${sha:0:7}"
  {
    echo "## 🔵🟢 Despliegue Blue-Green del backend"
    echo "| Paso | Resultado |"; echo "|---|---|"
    echo "| Color activo antes | \`$live\` |"
    echo "| Color de destino | \`$idle\` |"
    echo "| Commit | \`${sha:0:7}\` |"
  } >>"$SUMMARY"

  deploy_service "$idle" "$sha"
  if ! wait_healthy "$(service_url "$idle")" "$sha"; then
    echo "| Health check de \`$idle\` | ❌ falló → no se cambia el tráfico, sigue en \`$live\` |" >>"$SUMMARY"
    fail "La versión nueva en '$idle' no pasó el health check. El tráfico sigue en '$live'."
  fi
  echo "| Health check de \`$idle\` | ✅ ok, commit \`${sha:0:7}\` |" >>"$SUMMARY"

  switch_to "$idle"

  if ! wait_healthy "$ROUTER_URL" "$sha"; then
    echo "| Verificación tras el cambio | ❌ falló → rollback automático a \`$live\` |" >>"$SUMMARY"
    switch_to "$live"
    fail "Falló la verificación después del cambio; se hizo rollback automático a '$live'."
  fi
  echo "| Tráfico de producción | ✅ ahora en \`$idle\` (el anterior, \`$live\`, queda listo para rollback) |" >>"$SUMMARY"
  log "Listo: producción en '$idle'. '$live' queda en espera para rollback."
}

cmd_switch() {
  local target="${1:?Falta el color}" before
  before=$(active_color)
  [ "$target" = "$before" ] && { log "El tráfico ya está en '$target'"; return 0; }
  wait_healthy "$(service_url "$target")" || fail "'$target' no está sano; no se cambia el tráfico."
  switch_to "$target"
  wait_healthy "$ROUTER_URL" || fail "El router no responde sano después del cambio."
  {
    echo "## ⏪ Rollback del backend"
    echo "| Antes | Después |"; echo "|---|---|"; echo "| \`$before\` | \`$target\` |"
  } >>"$SUMMARY"
}

cmd_status() {
  local active ok=0 name url body
  active=$(active_color) || active="desconocido"
  echo "## 📈 Monitoreo del backend" >>"$SUMMARY"
  echo "| Servicio | Estado | Base de datos | Commit |" >>"$SUMMARY"
  echo "|---|---|---|---|" >>"$SUMMARY"
  for name in router blue green; do
    url=$(service_url "$name")
    if body=$(fetch "$url$HEALTH_PATH" 2>/dev/null); then
      echo "| $name$([ "$name" = "$active" ] && echo ' (activo)') | ✅ $(jq -r .status <<<"$body") | $(jq -r .database <<<"$body") | \`$(jq -r .commit <<<"$body" | cut -c1-7)\` |" >>"$SUMMARY"
    else
      echo "| $name$([ "$name" = "$active" ] && echo ' (activo)') | ❌ sin respuesta | - | - |" >>"$SUMMARY"
      [ "$name" = "router" ] && ok=1
    fi
  done
  echo "Color activo: **$active**" >>"$SUMMARY"
  [ "$ok" -eq 0 ] || fail "Producción (router) no responde al health check"
  log "Producción sana. Color activo: $active"
}

case "${1:-}" in
  active) active_color ;;
  deploy) cmd_deploy "${2:-}" ;;
  switch) cmd_switch "${2:-}" ;;
  status) cmd_status ;;
  *) echo "Uso: $0 {active|deploy <sha>|switch <blue|green>|status}"; exit 2 ;;
esac
