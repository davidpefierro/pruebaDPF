#!/usr/bin/env bash
set -u
export SUPPRESS_LABEL_WARNING=True

OCI="timeout 300 ${OCI_BIN:-$HOME/.local/bin/oci}"
MAX_SEGUNDOS=${MAX_SEGUNDOS:-0}
MAX_RONDAS=${MAX_RONDAS:-0}
OCPUS=${OCPUS:-4}
MEM=${MEM:-24}
DISK=${DISK:-50}
ESPERA=${ESPERA:-180}
PAUSA=${PAUSA:-30}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/id_ed25519.pub}
A1="VM.Standard.A1.Flex"
MICRO="VM.Standard.E2.1.Micro"

log() { echo "[$(date '+%F %T')] $*"; }

TENANCY=$(awk -F= '/^tenancy/{gsub(/ /,"",$2); print $2}' "$HOME/.oci/config")
COMP=${COMP:-$TENANCY}
[ -n "$TENANCY" ] || { log "No encuentro tenancy en ~/.oci/config"; exit 1; }

AD=$($OCI iam availability-domain list -c "$TENANCY" --query 'data[0].name' --raw-output) \
  || { log "Fallo autenticando con OCI. Revisa ~/.oci/config y la API key."; exit 1; }
SUBNET=$($OCI network subnet list -c "$COMP" --all \
  --query 'data[?"prohibit-public-ip-on-vnic"==`false` && "lifecycle-state"==`AVAILABLE`] | [0].id' --raw-output)
imagen() {
  $OCI compute image list -c "$COMP" --operating-system "Canonical Ubuntu" \
    --operating-system-version "24.04" --shape "$1" --sort-by TIMECREATED --sort-order DESC \
    --query 'data[0].id' --raw-output
}
IMG_A1=$(imagen "$A1")
IMG_MICRO=$(imagen "$MICRO")

log "AD=$AD"
log "Subnet=$SUBNET"
log "Imagen A1 (ARM)=$IMG_A1"
log "Imagen Micro (x86)=$IMG_MICRO"
log "A1 ${OCPUS} OCPU / ${MEM} GB + Micro, disco ${DISK} GB, espera ${ESPERA}s"
for v in "$AD" "$SUBNET" "$IMG_A1" "$IMG_MICRO"; do
  case "$v" in ""|null|None) log "Falta AD, subred pública o imagen. Abortando."; exit 1;; esac
done

existe() {
  local n
  n=$($OCI compute instance list -c "$COMP" \
    --query "length(data[?shape=='$1' && \"lifecycle-state\"!='TERMINATED' && \"lifecycle-state\"!='TERMINATING'])" \
    --raw-output 2>/dev/null)
  case "$n" in ''|*[!0-9]*) n=0;; esac
  echo "$n"
}

avisar_creada() {
  local id=$1 et=$2 ip=""
  log "¡CREADA $et! $id"
  log "Esperando IP pública..."
  for _ in $(seq 1 30); do
    ip=$($OCI compute instance list-vnics --instance-id "$id" \
      --query 'data[0]."public-ip"' --raw-output 2>/dev/null)
    case "$ip" in ""|null|None) sleep 20;; *) break;; esac
  done
  log "IP pública $et: ${ip:-desconocida}"
  log "Conéctate con:  ssh ubuntu@${ip:-IP}"

}

lanzar() {
  local shape=$1 out rc id
  if [ "$shape" = "$A1" ]; then
    out=$($OCI compute instance launch -c "$COMP" --availability-domain "$AD" --shape "$A1" \
      --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEM}" \
      --image-id "$IMG_A1" --subnet-id "$SUBNET" --assign-public-ip true \
      --boot-volume-size-in-gbs "$DISK" --display-name "a1-free" \
      --ssh-authorized-keys-file "$SSH_KEY" 2>&1)
  else
    out=$($OCI compute instance launch -c "$COMP" --availability-domain "$AD" --shape "$MICRO" \
      --image-id "$IMG_MICRO" --subnet-id "$SUBNET" --assign-public-ip true \
      --boot-volume-size-in-gbs "$DISK" --display-name "micro-free" \
      --ssh-authorized-keys-file "$SSH_KEY" 2>&1)
  fi
  rc=$?
  if [ $rc -eq 0 ]; then
    id=$(echo "$out" | grep -o '"id": "ocid1.instance[^"]*' | head -1 | cut -d'"' -f4)
    if [ "$shape" = "$A1" ]; then avisar_creada "$id" "A1"; else avisar_creada "$id" "Micro"; fi
    return 0
  fi
  if echo "$out" | grep -qiE 'capacity'; then
    log "  $shape: sin capacidad."; return 1
  elif echo "$out" | grep -qiE 'TooManyRequests|Too many requests'; then
    log "  $shape: too many requests."; return 2
  elif echo "$out" | grep -qiE 'NotAuthenticated|NotAuthorized|LimitExceeded|QuotaExceeded'; then
    log "  $shape: error que no se arregla reintentando:"; echo "$out" | head -20; return 3
  else
    log "  $shape: error inesperado:"; echo "$out" | grep -E '"(message|code|status)"'; return 1
  fi
}

micro_activa=1
ronda=0
while true; do
  [ "$(existe "$A1")" = "0" ] || { log "Ya existe una instancia A1. Paro."; exit 0; }
  if [ $micro_activa -eq 1 ] && [ "$(existe "$MICRO")" != "0" ]; then
    log "Ya existe la Micro; a partir de ahora solo busco A1."
    micro_activa=0
  fi

  ronda=$((ronda + 1))
  log "Ronda #$ronda..."
  espera=$ESPERA

  lanzar "$A1"; r=$?
  case $r in
    0) log "A1 conseguida. Paro."; exit 0;;
    2) espera=600;;
    3) exit 1;;
  esac

  if [ $micro_activa -eq 1 ] && [ $r -ne 2 ]; then
    sleep "$PAUSA"
    lanzar "$MICRO"; m=$?
    case $m in
      0) micro_activa=0; log "Micro conseguida; sigo buscando la A1.";;
      2) espera=600;;
      3) log "La Micro da error fatal; dejo de intentarla."; micro_activa=0;;
    esac
  fi

  if [ "$MAX_RONDAS" -gt 0 ] && [ $ronda -ge "$MAX_RONDAS" ]; then
    log "Límite de $MAX_RONDAS rondas alcanzado. Fin de esta ejecución."; exit 0
  fi
  if [ "$MAX_SEGUNDOS" -gt 0 ] && [ $((SECONDS + espera + 240)) -ge "$MAX_SEGUNDOS" ]; then
    log "Se acaba el tiempo de esta ejecución. Fin."; exit 0
  fi
  log "Siguiente ronda en ${espera}s."
  sleep "$espera"
done
