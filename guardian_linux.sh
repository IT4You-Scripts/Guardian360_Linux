#!/usr/bin/env bash
# =============================================================================
# Guardian 360 - Linux Edition (Silent Console + Final API Status Only)
# - Cliente via parâmetro: -Cliente "Nome"
# - Varre automaticamente mounts em /mnt
# - Reparo OFFLINE em ext2/3/4: umount -> e2fsck/fsck -> mount
#   (por padrão em TODA execução; com FSCK_FORCE_DAYS > 0 só quando o sistema de
#    arquivos não está "clean" ou a última checagem é mais antiga que esse prazo)
# - Solta cópias PRIVADAS do ponto de montagem mantidas por outros serviços
#   (ex.: jitterentropy-rngd no Debian 12), que impedem o fsck ("is in use")
# - Para Samba e CrashPlan antes do fsck e volta depois
# - NÃO imprime nada durante a execução no console
# - No FINAL, imprime apenas: API OK/FAIL (HTTP/curl_rc)
# - Tudo detalhado fica no LOG e no JSON local
#
# Configuração opcional por servidor: /root/guardian/guardian_linux.conf
#   (precisa ser do root e sem permissão de escrita para grupo/outros)
#   FSCK_FORCE_DAYS=0         # 0 = checa toda execução (padrão); N = só se o disco
#                             #     não estiver clean ou a última checagem tiver N dias ou mais
#   LIBERAR_NS=1              # 1 = soltar cópias privadas do ponto de montagem (padrão); 0 = não
#   RETENCAO_JSON_DIAS=365    # apaga JSONs locais mais antigos que isso
# =============================================================================
# NOTA: sem 'set -e' de propósito (evita saídas silenciosas em caso de erro)
set -uo pipefail
umask 077
export LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
cd / || exit 1

CLIENTE=""
DIAGNOSTICO=0
API_URL="https://guardian.it4you.com.br/api/insert-linux"
API_CONNECT_TIMEOUT=15
API_MAX_TIME=90

BASE_DIR="/root/guardian"
LOG_FILE="$BASE_DIR/guardian_linux.log"
CONF_FILE="$BASE_DIR/guardian_linux.conf"
LOCK_DIR="/run/guardian_linux.lock"
MNT_ROOT="/mnt"
CP_DIR="/usr/local/crashplan"
PROC_ROOT="/proc"

# Valores padrão (podem ser trocados pelo arquivo de configuração)
FSCK_FORCE_DAYS=0
LIBERAR_NS=1
RETENCAO_JSON_DIAS=365
LOG_MAX_BYTES=5242880
LOG_KEEP_LINES=20000

mkdir -p "$BASE_DIR"
touch "$LOG_FILE"

# -------------------------
# Logging (somente arquivo)
# -------------------------
log() {
  local level="$1"; shift
  local msg="$*"
  printf "%s [%s] %s\n" "$(date '+%F %T')" "$level" "$msg" >> "$LOG_FILE"
}

# Trecho curto e em uma linha de um texto (para log/detalhes)
snip() {
  printf '%s' "${1:-}" | tr '\n\r' '  ' | cut -c1-"${2:-300}" | sed -E 's/ +$//' 
}

# Final de um texto, em uma linha (o e2fsck termina com o resumo "X files, Y blocks")
snip_end() {
  printf '%s' "${1:-}" | tr '\n\r' '  ' | sed -E 's/ +$//' | tail -c "${2:-300}" | sed -E 's/^ +//'
}

# Impressão final mínima no console
final_ok() {
  echo "OK: $1"
}
final_fail() {
  echo "FAIL: $1"
}

die() {
  log ERROR "$*"
  final_fail "$*"
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Dependência ausente: $1"
}

safe_json() {
  # Retorna JSON válido ou [] (sem despejar erros no console)
  local output="${1:-}"
  if [[ -z "$output" ]]; then
    echo "[]"
    return
  fi
  if echo "$output" | jq -e . >/dev/null 2>&1; then
    echo "$output"
  else
    echo "[]"
  fi
}

# -------------------------
# Configuração opcional por servidor
# -------------------------
load_conf() {
  [[ -f "$CONF_FILE" && ! -L "$CONF_FILE" ]] || return 0
  local owner perms
  owner="$(stat -c '%u' "$CONF_FILE" 2>/dev/null || echo x)"
  perms="$(stat -c '%a' "$CONF_FILE" 2>/dev/null || echo 777)"
  if [[ "$owner" != "0" ]] || (( (8#$perms & 8#022) != 0 )); then
    log WARNING "CONF: $CONF_FILE ignorado (precisa ser do root e sem escrita para grupo/outros)"
    return 0
  fi
  # shellcheck disable=SC1090
  source "$CONF_FILE" 2>/dev/null || log WARNING "CONF: erro ao ler $CONF_FILE"
  [[ "$FSCK_FORCE_DAYS" =~ ^[0-9]+$ ]] || FSCK_FORCE_DAYS=0
  [[ "$LIBERAR_NS" =~ ^[01]$ ]] || LIBERAR_NS=1
  [[ "$RETENCAO_JSON_DIAS" =~ ^[0-9]+$ ]] || RETENCAO_JSON_DIAS=365
  log INFO "CONF: carregado (FSCK_FORCE_DAYS=$FSCK_FORCE_DAYS LIBERAR_NS=$LIBERAR_NS RETENCAO_JSON_DIAS=$RETENCAO_JSON_DIAS)"
}

# -------------------------
# PARSER
# -------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -Cliente|--cliente)
      CLIENTE="${2:-}"
      shift 2
      ;;
    -Diagnostico|--diagnostico)
      DIAGNOSTICO=1
      shift
      ;;
    *)
      die "Parâmetro desconhecido: $1"
      ;;
  esac
done

[[ "$DIAGNOSTICO" == "1" || -n "$CLIENTE" ]] || die "-Cliente obrigatório"

# -------------------------
# DEPENDÊNCIAS
# -------------------------
need_cmd jq
need_cmd curl
need_cmd hostname
need_cmd date
need_cmd uname
need_cmd findmnt
need_cmd lsblk
need_cmd df
need_cmd ip
need_cmd mountpoint
need_cmd mount
need_cmd umount
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd cut
need_cmd xargs
need_cmd nproc
need_cmd free
need_cmd uptime
need_cmd who
need_cmd find
need_cmd stat

FSCK_BIN=""
if command -v e2fsck >/dev/null 2>&1; then
  FSCK_BIN="e2fsck"
elif command -v fsck >/dev/null 2>&1; then
  FSCK_BIN="fsck"
else
  die "Nem e2fsck nem fsck encontrados"
fi

# =============================================================================
# CONTROLE DE EXECUÇÃO ÚNICA (trava por PID, sem descritor herdável)
# Obs.: não usa flock/descritor aberto, para que daemons iniciados por este
# script (ex.: CrashPlan) não herdem a trava e a mantenham presa.
# =============================================================================
LOCK_OWNED="false"

acquire_lock() {
  local pid
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
    LOCK_OWNED="true"
    return 0
  fi
  pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [[ -n "$pid" && -r "$PROC_ROOT/$pid/cmdline" ]] \
     && tr '\0' ' ' < "$PROC_ROOT/$pid/cmdline" 2>/dev/null | grep -q 'guardian_linux'; then
    return 1
  fi
  log WARNING "LOCK: trava antiga (pid=${pid:-?}) sem processo ativo; removendo"
  rm -rf "$LOCK_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
    LOCK_OWNED="true"
    return 0
  fi
  return 1
}

release_lock() {
  if [[ "$LOCK_OWNED" == "true" ]]; then
    rm -rf "$LOCK_DIR"
    LOCK_OWNED="false"
  fi
}

# =============================================================================
# SAMBA CONTROL (stop/start) - variáveis ficam no shell principal
# =============================================================================
SAMBA_WAS_ACTIVE="false"
SAMBA_STOPPED="false"
SAMBA_UNITS_ACTIVE=()

detect_samba_units() {
  SAMBA_UNITS_ACTIVE=()
  SAMBA_WAS_ACTIVE="false"

  command -v systemctl >/dev/null 2>&1 || return 0

  local candidates=(smbd nmbd samba smb winbind)
  local list u
  list="$(systemctl list-unit-files --type=service 2>/dev/null | awk '{print $1}' || true)"

  for u in "${candidates[@]}"; do
    if echo "$list" | grep -qx "${u}.service"; then
      if [[ "$(systemctl is-active "${u}.service" 2>/dev/null || true)" == "active" ]]; then
        SAMBA_UNITS_ACTIVE+=("${u}.service")
        SAMBA_WAS_ACTIVE="true"
      fi
    fi
  done
}

stop_samba_if_running() {
  [[ "$SAMBA_STOPPED" == "true" ]] && return 0
  detect_samba_units
  [[ "$SAMBA_WAS_ACTIVE" == "true" ]] || return 0

  log INFO "SAMBA: parando serviços: ${SAMBA_UNITS_ACTIVE[*]}"
  local unit
  for unit in "${SAMBA_UNITS_ACTIVE[@]}"; do
    systemctl stop "$unit" 2>/dev/null || true
  done
  SAMBA_STOPPED="true"
}

start_samba_back_if_needed() {
  [[ "$SAMBA_STOPPED" == "true" ]] || return 0

  log INFO "SAMBA: subindo serviços: ${SAMBA_UNITS_ACTIVE[*]}"
  local unit
  for unit in "${SAMBA_UNITS_ACTIVE[@]}"; do
    systemctl start "$unit" 2>/dev/null || true
  done
  SAMBA_STOPPED="false"
}

# =============================================================================
# CRASHPLAN CONTROL: para antes do reparo e só volta DEPOIS dele
# =============================================================================
CP_SERVICE="$CP_DIR/bin/service.sh"
CP_STOPPED="false"

crashplan_stop() {
  if [[ ! -x "$CP_SERVICE" ]]; then
    log INFO "CRASHPLAN: service.sh não encontrado/executável, pulando"
    return 0
  fi
  log INFO "CRASHPLAN: parando serviço"
  "$CP_SERVICE" stop >/dev/null 2>&1 || true
  CP_STOPPED="true"

  log INFO "CRASHPLAN: limpando cache ($CP_DIR/cache/*)"
  rm -fr "${CP_DIR:?}/cache/"* >/dev/null 2>&1 || true
}

crashplan_start_if_needed() {
  [[ "$CP_STOPPED" == "true" ]] || return 0
  log INFO "CRASHPLAN: iniciando serviço"
  "$CP_SERVICE" start >/dev/null 2>&1 || true
  CP_STOPPED="false"
}

# Ao sair (inclusive em erro ou sinal): religa o que foi parado e solta a trava
cleanup() {
  crashplan_start_if_needed
  start_samba_back_if_needed
  [[ -n "${FS_ITEMS:-}" ]] && rm -f "$FS_ITEMS"
  release_lock
}
trap cleanup EXIT
trap 'log WARNING "Sinal recebido; encerrando"; exit 143' TERM INT HUP

# =============================================================================
# COLETORES (JSON) - sem saída no console
# =============================================================================
collect_hardware() {
  local distro kernel processador cores ram
  distro="$(grep -m1 PRETTY_NAME /etc/os-release 2>/dev/null | cut -d'"' -f2 || echo "unknown")"
  kernel="$(uname -r 2>/dev/null || echo "unknown")"
  processador="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d':' -f2 | xargs || echo "unknown")"
  cores="$(nproc 2>/dev/null || echo 0)"
  ram="$(free -g 2>/dev/null | awk '/^Mem:/{print $2}' || echo 0)"

  jq -n \
    --arg distro "$distro" \
    --arg kernel "$kernel" \
    --arg processador "$processador" \
    --argjson cores "$cores" \
    --argjson ram "$ram" \
    '{distro:$distro,kernel:$kernel,processador:$processador,cores:$cores,ram_total_gb:$ram}'
}

# Estado SMART de um disco: PASSED, FAILED ou Unknown (smartctl é opcional)
get_smart_status() {
  local dev="$1" out
  command -v smartctl >/dev/null 2>&1 || { echo "Unknown"; return; }
  out="$(timeout 30 smartctl -H "$dev" 2>/dev/null || true)"
  if grep -qi 'FAILED' <<< "$out"; then
    echo "FAILED"
  elif grep -qiE 'PASSED|SMART Health Status: OK' <<< "$out"; then
    echo "PASSED"
  else
    echo "Unknown"
  fi
}

collect_disks() {
  local virt="false"
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt --quiet && virt="true" || true
  fi

  local out
  out="$(
    lsblk -d -b -n -o NAME,SIZE,ROTA,MODEL 2>/dev/null |
      awk '
        $1 ~ /^(sd|vd|nvme)/ {
          name=$1; size=$2; rota=$3;
          model="";
          for (i=4;i<=NF;i++) model = model (i==4 ? "" : " ") $i;
          print name "|" size "|" rota "|" model
        }
      ' |
      while IFS="|" read -r name size rota model; do
        local tipo smart_status
        if [[ "$virt" == "true" ]]; then
          tipo="Virtual"; smart_status="VirtualDisk"
        else
          [[ "$rota" == "0" ]] && tipo="SSD" || tipo="HDD"
          smart_status="$(get_smart_status "/dev/$name")"
        fi

        jq -n \
          --arg device "/dev/$name" \
          --arg modelo "${model:-unknown}" \
          --arg tipo "$tipo" \
          --argjson capacidade_gb "$(( size / 1073741824 ))" \
          --arg smart_status "$smart_status" \
          '{device:$device,modelo:$modelo,tipo:$tipo,capacidade_gb:$capacidade_gb,smart_status:$smart_status}'
      done | jq -s '.'
  )"
  safe_json "$out"
}

collect_partitions() {
  local out
  out="$(
    df -T -BG -x tmpfs -x devtmpfs 2>/dev/null |
      awk 'NR>1 && $1 ~ "^/dev" {
        gsub("G","",$3); gsub("G","",$4); gsub("G","",$5);
        gsub("%","",$6);
        print $1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6 "|" $7
      }' |
      while IFS="|" read -r dev fstype size used avail pct mnt; do
        jq -n \
          --arg device "$dev" \
          --arg filesystem "$fstype" \
          --argjson tamanho_gb "$size" \
          --argjson usado_gb "$used" \
          --argjson livre_gb "$avail" \
          --argjson usado_pct "$pct" \
          --arg montado_em "$mnt" \
          '{device:$device,filesystem:$filesystem,tamanho_gb:$tamanho_gb,usado_gb:$usado_gb,livre_gb:$livre_gb,usado_pct:$usado_pct,montado_em:$montado_em}'
      done | jq -s '.'
  )"
  safe_json "$out"
}

collect_network() {
  local gw dns1 dns2
  gw="$(ip route 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
  dns1="$(awk '/nameserver/ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  dns2="$(awk '/nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | sed -n '2p' || true)"

  local out
  out="$(
    ip -o -4 addr show 2>/dev/null |
      while read -r line; do
        local iface ipaddr mac status speed
        iface="$(echo "$line" | awk '{print $2}')"
        [[ "$iface" == "lo" ]] && continue
        ipaddr="$(echo "$line" | awk '{print $4}' | cut -d/ -f1)"
        mac="$(cat "/sys/class/net/$iface/address" 2>/dev/null | tr '[:lower:]' '[:upper:]' || echo "")"
        status="$(cat "/sys/class/net/$iface/operstate" 2>/dev/null || echo "unknown")"
        speed="unknown"
        if command -v ethtool >/dev/null 2>&1; then
          speed="$(ethtool "$iface" 2>/dev/null | awk -F': ' '/Speed:/ {print $2; exit}' || echo "unknown")"
        fi

        jq -n \
          --arg interface "$iface" \
          --arg ip "$ipaddr" \
          --arg mac "$mac" \
          --arg gateway "$gw" \
          --arg dns_primario "$dns1" \
          --arg dns_secundario "$dns2" \
          --arg status "$status" \
          --arg velocidade "$speed" \
          '{interface:$interface,ip:$ip,mac:$mac,gateway:$gateway,dns_primario:$dns_primario,dns_secundario:$dns_secundario,status:$status,velocidade:$velocidade}'
      done | jq -s '.'
  )"
  safe_json "$out"
}

collect_cron() {
  local out
  out="$(
    { crontab -l 2>/dev/null || true; } |
      sed '/^\s*#/d;/^\s*$/d' |
      while IFS= read -r line; do
        local sched cmd
        if [[ "$line" == @* ]]; then
          sched="${line%% *}"
          cmd="${line#* }"
        else
          sched="$(echo "$line" | awk '{print $1,$2,$3,$4,$5}')"
          cmd="$(echo "$line" | cut -d' ' -f6-)"
        fi
        jq -n --arg usuario "root" --arg schedule "$sched" --arg comando "$cmd" \
          '{usuario:$usuario,schedule:$schedule,comando:$comando}'
      done | jq -s '.'
  )"
  safe_json "$out"
}

collect_services() {
  local out
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "[]"
    return
  fi

  out="$(
    for s in smbd nmbd winbind ssh sshd cron crond apache2 nginx mysql mariadb postgresql docker; do
      local status enabled
      status="$(systemctl is-active "$s" 2>/dev/null || true)"
      [[ -z "$status" || "$status" == "unknown" ]] && continue
      enabled="$(systemctl is-enabled "$s" 2>/dev/null || echo "unknown")"
      jq -n --arg nome "$s" --arg status "$status" --arg enabled "$enabled" \
        '{nome:$nome,status:$status,enabled:$enabled}'
    done | jq -s '.'
  )"
  safe_json "$out"
}

collect_users() {
  local out
  out="$(
    awk -F: '($3>=1000 || $3==0) {print $1":"$3":"$4":"$6":"$7}' /etc/passwd 2>/dev/null |
      while IFS=: read -r u uid gid home shell; do
        jq -n \
          --arg usuario "$u" \
          --argjson uid "$uid" \
          --argjson gid "$gid" \
          --arg home "$home" \
          --arg shell "$shell" \
          '{usuario:$usuario,uid:$uid,gid:$gid,home:$home,shell:$shell,ultimo_login:"Unknown"}'
      done | jq -s '.'
  )"
  safe_json "$out"
}

# =============================================================================
# LIMPEZA DE LIXEIRAS (somente se o HD estiver realmente montado)
# =============================================================================
clean_trash() {
  local dirs=(
    "$MNT_ROOT/hd-dados/LIXEIRA"
    "$MNT_ROOT/hd-backup/BACKUP/LIXEIRA"
    "$MNT_ROOT/hd-backup/OBSOLETOS"
    "$MNT_ROOT/hd-dados2/LIXEIRA"
    "$MNT_ROOT/hd-backup2/BACKUP/LIXEIRA"
    "$MNT_ROOT/hd-backup2/OBSOLETOS"
  )
  local d hd
  for d in "${dirs[@]}"; do
    # ponto de montagem do HD = primeiros níveis abaixo de $MNT_ROOT
    hd="$MNT_ROOT/$(printf '%s' "${d#"$MNT_ROOT"/}" | cut -d/ -f1)"
    if ! mountpoint -q "$hd"; then
      log INFO "CLEAN_TRASH: ignorado (HD não montado): $d"
    elif [[ ! -d "$d" ]]; then
      log INFO "CLEAN_TRASH: ignorado (pasta não existe): $d"
    else
      log INFO "CLEAN_TRASH: limpando $d"
      # apaga o conteúdo (inclusive arquivos ocultos), mantém a pasta
      find "${d:?}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    fi
  done
}

# =============================================================================
# BACKUP DAS CONFIGURAÇÕES DO FILESERVER
# =============================================================================
backup_fileserver() {
  if [[ -x "/root/scripts/backup-fileserver.sh" ]]; then
    log INFO "BACKUP_FILESERVER: executando /root/scripts/backup-fileserver.sh"
    /root/scripts/backup-fileserver.sh >> /var/log/backup-fileserver.log 2>&1 || \
      log WARNING "BACKUP_FILESERVER: script retornou código de erro $?"
  else
    log INFO "BACKUP_FILESERVER: script não encontrado/executável, pulando"
  fi
}

# =============================================================================
# Limpeza Mail e Journal
# Objetivo: impedir crescimento de /var/mail e logs em Debian 10/12
# =============================================================================
clean_mail_journal() {
  truncate -s 0 /var/mail/root 2>/dev/null || true
  truncate -s 0 /var/mail/scanner 2>/dev/null || true
  truncate -s 0 /var/spool/mail/root 2>/dev/null || true
  truncate -s 0 /var/spool/mail/scanner 2>/dev/null || true
  apt-get clean 2>/dev/null || true
  journalctl --rotate 2>/dev/null || true
  journalctl --vacuum-size=500M 2>/dev/null || true
}

# =============================================================================
# REPARO OFFLINE em /mnt
# =============================================================================

# Decide se o disco precisa de checagem. Imprime "need|motivo" ou "skip|motivo".
# Lê o estado com tune2fs (funciona com o disco montado).
fsck_decision() {
  local dev="$1" info state last epoch now age
  info="$(tune2fs -l "$dev" 2>/dev/null || true)"
  state="$(awk '/^Filesystem state:/ {sub(/^Filesystem state: */,""); print; exit}' <<< "$info")"
  last="$(awk '/^Last checked:/ {sub(/^Last checked: */,""); print; exit}' <<< "$info")"

  if [[ -z "$state" ]]; then
    echo "need|não foi possível ler o estado do sistema de arquivos (tune2fs)"; return
  fi
  if [[ "$state" != "clean" ]]; then
    echo "need|estado do sistema de arquivos: $state"; return
  fi
  if (( FSCK_FORCE_DAYS <= 0 )); then
    echo "need|checagem forçada em toda execução (FSCK_FORCE_DAYS=0)"; return
  fi
  epoch="$(date -d "$last" +%s 2>/dev/null || true)"
  if [[ -z "$epoch" ]]; then
    echo "need|data da última checagem ilegível ($last)"; return
  fi
  now="$(date +%s)"
  age=$(( (now - epoch) / 86400 ))
  if (( age >= FSCK_FORCE_DAYS )); then
    echo "need|última checagem há $age dias (limite $FSCK_FORCE_DAYS)"
  else
    echo "skip|última checagem em $last ($age dias; limite $FSCK_FORCE_DAYS)"
  fi
}

# Processos que ainda enxergam $1 (ponto de montagem) em OUTRO espaço de
# montagem, depois do umount no espaço principal. Uma linha por espaço:
# "pid|espaço|comando". São as cópias que impedem o fsck ("dispositivo ocupado").
find_private_mount_holders() {
  local mp="$1" my_ns p pid ns cmd seen=" "
  my_ns="$(readlink "$PROC_ROOT/self/ns/mnt" 2>/dev/null || true)"
  for p in "$PROC_ROOT"/[0-9]*; do
    pid="${p##*/}"
    ns="$(readlink "$p/ns/mnt" 2>/dev/null || true)"
    [[ -n "$ns" && "$ns" != "$my_ns" ]] || continue
    [[ -r "$p/mountinfo" ]] || continue
    awk -v mp="$mp" '$5==mp {f=1} END{exit !f}' "$p/mountinfo" 2>/dev/null || continue
    [[ "$seen" == *" $ns "* ]] && continue
    seen+="$ns "
    cmd="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null | cut -c1-60)"
    echo "$pid|$ns|${cmd% }"
  done
}

# Desmonta $1 dentro dos espaços de montagem que ainda o mantêm
release_private_mounts() {
  local mp="$1" pid ns cmd
  command -v nsenter >/dev/null 2>&1 || { log WARNING "FS_REPAIR: nsenter não encontrado; não foi possível liberar $mp"; return 0; }
  while IFS='|' read -r pid ns cmd; do
    [[ -n "$pid" ]] || continue
    if nsenter -t "$pid" -m -- umount "$mp" >/dev/null 2>&1; then
      log INFO "FS_REPAIR: $mp liberado no espaço $ns (pid $pid: $cmd)"
    else
      log WARNING "FS_REPAIR: não foi possível liberar $mp no espaço $ns (pid $pid: $cmd)"
    fi
  done <<< "$(find_private_mount_holders "$mp")"
}

# Acrescenta um resultado ao arquivo $FS_ITEMS (um JSON por linha)
fs_emit_short() {  # mount device fstype status details
  jq -nc --arg mount "$1" --arg device "$2" --arg fstype "$3" --arg status "$4" --arg details "$5" \
    '{mountpoint:$mount,device:$device,fstype:$fstype,status:$status,details:$details}' >> "$FS_ITEMS"
}

fs_emit_full() {  # mount device fstype status mode rc1 rc2 details
  jq -nc \
    --arg mount "$1" --arg device "$2" --arg fstype "$3" --arg status "$4" \
    --arg fsck_mode "$5" --argjson rc1 "$6" --argjson rc2 "$7" --arg details "$8" \
    '{mountpoint:$mount, device:$device, fstype:$fstype,
      status:$status, fsck_mode:$fsck_mode,
      fsck_rc_stage1:$rc1, fsck_rc_stage2:$rc2,
      details:$details}' >> "$FS_ITEMS"
}

repair_mnt_filesystems() {
  log INFO "FS_REPAIR: iniciando ($MNT_ROOT, reparo offline sob demanda)"

  FS_ITEMS="$(mktemp "$BASE_DIR/.fs_items.XXXXXX")"
  : > "$FS_ITEMS"

  mapfile -t lines < <(
    findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null |
      awk -v root="$MNT_ROOT/" 'index($1, root)==1 {print $1 "|" $2 "|" $3 "|" $4}' |
      awk -F'|' '{ print length($1) "|" $0 }' |
      sort -t'|' -k1,1nr |
      cut -d'|' -f2-
  )

  local entry mp dev fstype opts
  local decision action reason
  local busy_info umount_ok attempt holders
  local mode out1 out2 rc1 rc2 rcall remount_ok status details

  for entry in "${lines[@]}"; do
    [[ -n "$entry" ]] || continue
    IFS='|' read -r mp dev fstype opts <<< "$entry"
    mp="${mp:-}"; dev="${dev:-}"; fstype="${fstype:-}"; opts="${opts:-}"

    if [[ -z "$mp" || -z "$dev" || -z "$fstype" ]]; then
      fs_emit_short "$mp" "$dev" "$fstype" "FAIL_META" "metadados incompletos do findmnt"
      continue
    fi

    case "$fstype" in
      ext2|ext3|ext4) ;;
      *)
        fs_emit_short "$mp" "$dev" "$fstype" "SKIPPED" "fstype não suportado para fsck offline automático"
        continue
        ;;
    esac

    if ! mountpoint -q "$mp"; then
      fs_emit_short "$mp" "$dev" "$fstype" "UNMOUNTED" "não estava montado"
      continue
    fi

    # Só desmonta (e para os serviços) se a checagem for necessária
    decision="$(fsck_decision "$dev")"
    action="${decision%%|*}"
    reason="${decision#*|}"
    if [[ "$action" == "skip" ]]; then
      log INFO "FS_REPAIR: $mp ($dev): checagem dispensada - $reason"
      fs_emit_full "$mp" "$dev" "$fstype" "OK" "nenhum" 0 0 "checagem dispensada: $reason"
      continue
    fi
    log INFO "FS_REPAIR: $mp ($dev): checagem necessária - $reason"

    stop_samba_if_running

    log INFO "FS_REPAIR: preparando desmontagem $mp ($dev)"
    sync
    sleep 1

    busy_info=""
    umount_ok="false"

    for attempt in 1 2 3; do
      if umount "$mp" 2>/dev/null; then
        umount_ok="true"
        break
      fi

      log WARNING "FS_REPAIR: umount falhou tentativa $attempt ($mp)"

      if command -v fuser >/dev/null 2>&1; then
        busy_info="$(fuser -vm "$mp" 2>&1 | tr '\n' ' ' | sed 's/"/'\''/g' || true)"
        log INFO "FS_REPAIR: processos segurando $mp -> $busy_info"

        log INFO "FS_REPAIR: enviando kill via fuser"
        fuser -km "$mp" 2>/dev/null || true
        sleep 2
      fi

      if umount "$mp" 2>/dev/null; then
        umount_ok="true"
        break
      fi

      sleep 2
    done

    # Sem umount lazy (-l): com o disco ainda em uso o fsck não pode rodar
    if [[ "$umount_ok" != "true" ]]; then
      log ERROR "FS_REPAIR: falha definitiva umount $mp"
      jq -nc \
        --arg mount "$mp" --arg device "$dev" --arg fstype "$fstype" --arg busy "$busy_info" \
        '{mountpoint:$mount,device:$device,fstype:$fstype,status:"FAIL_UMOUNT",busy_processes:$busy}' >> "$FS_ITEMS"
      continue
    fi

    # Cópias privadas do ponto de montagem em outros espaços de montagem
    holders="$(find_private_mount_holders "$mp")"
    if [[ -n "$holders" ]]; then
      log WARNING "FS_REPAIR: $mp ainda montado em outro espaço de montagem: $(snip "$holders" 400)"
      if [[ "$LIBERAR_NS" == "1" ]]; then
        release_private_mounts "$mp"
      else
        log WARNING "FS_REPAIR: liberação desativada (LIBERAR_NS=0); para ativar, use LIBERAR_NS=1 em $CONF_FILE ou remova a linha; o fsck deve falhar com 'dispositivo ocupado'"
      fi
    fi

    log INFO "FS_REPAIR: fsck offline $dev"
    rc1=0; rc2=0; out1=""; out2=""
    mode="$FSCK_BIN -p -f"

    out1="$("$FSCK_BIN" -p -f "$dev" 2>&1)"; rc1=$?
    log INFO "FS_REPAIR: $mode $dev -> rc=$rc1 | $(snip_end "$out1")"
    # Ainda ocupado mesmo depois de soltar as cópias: solta de novo e tenta mais uma vez
    if (( rc1 == 8 )) && [[ "$LIBERAR_NS" == "1" ]] && grep -qiE 'in use|busy' <<< "$out1"; then
      log WARNING "FS_REPAIR: $dev ainda ocupado após a liberação; liberando de novo e tentando mais uma vez"
      release_private_mounts "$mp"
      sleep 3
      out1="$("$FSCK_BIN" -p -f "$dev" 2>&1)"; rc1=$?
      log INFO "FS_REPAIR: $mode $dev (nova tentativa) -> rc=$rc1 | $(snip_end "$out1")"
    fi
    if (( (rc1 & 4) != 0 )); then
      mode="$FSCK_BIN -p -f + $FSCK_BIN -y -f"
      out2="$("$FSCK_BIN" -y -f "$dev" 2>&1)"; rc2=$?
      log INFO "FS_REPAIR: $FSCK_BIN -y -f $dev -> rc=$rc2 | $(snip_end "$out2")"
    fi

    log INFO "FS_REPAIR: mount $mp"
    remount_ok=true
    if ! mount "$mp" 2>/dev/null; then
      if [[ -n "$opts" ]]; then
        if ! mount -t "$fstype" -o "$opts" "$dev" "$mp" 2>/dev/null; then remount_ok=false; fi
      else
        if ! mount -t "$fstype" "$dev" "$mp" 2>/dev/null; then remount_ok=false; fi
      fi
    fi

    # fsck: 1/2 = erros corrigidos | 4 = erros não corrigidos | 8 = erro
    # operacional (inclui "dispositivo ocupado") | 16 uso | 32 cancelado | 128 lib
    rcall=$(( rc1 | rc2 ))
    status="OK"
    details="fsck concluído sem erros - motivo da checagem: $reason"

    if (( (rcall & (8 | 16 | 32 | 128)) != 0 )); then
      if grep -qiE 'busy|in use|mounted' <<< "$out1 $out2"; then
        status="FAIL_FSCK_BUSY"
        details="fsck não rodou: dispositivo ocupado (rc=$rcall): $(snip_end "$out1 $out2" 200)"
      else
        status="FAIL_FSCK_OPERROR"
        details="fsck retornou erro operacional (rc=$rcall): $(snip_end "$out1 $out2" 200)"
      fi
    elif (( (rc2 & 4) != 0 )); then
      status="FAIL_FSCK_UNCORRECTED"
      details="erros permaneceram mesmo após -y (rc=$rc2)"
    elif (( (rcall & 3) != 0 )); then
      details="fsck corrigiu erros automaticamente (rc=$rcall) - motivo da checagem: $reason"
    fi

    if [[ "$remount_ok" != "true" ]]; then
      status="FAIL_REMOUNT"
      details="não foi possível remontar após fsck"
    fi

    fs_emit_full "$mp" "$dev" "$fstype" "$status" "$mode" "$rc1" "$rc2" "$details"
  done

  start_samba_back_if_needed
  log INFO "FS_REPAIR: finalizado"

  FS_REPAIR="$(jq -s 'map(select(type=="object"))' "$FS_ITEMS" 2>/dev/null || echo "[]")"
  rm -f "$FS_ITEMS"
  FS_REPAIR="$(safe_json "$FS_REPAIR")"
}

# =============================================================================
# MODO DIAGNÓSTICO (-Diagnostico): somente leitura, nada é alterado
# Mostra, para cada ponto de montagem em /mnt, se o fsck seria feito e quais
# processos têm o mesmo ponto montado em OUTRO espaço de montagem (e se a cópia
# é "escrava" - o umount se propaga - ou PRIVADA - impede o fsck).
# =============================================================================
diagnostico() {
  echo "Guardian Linux - diagnóstico (somente leitura; nada será alterado)"
  echo "Configuração: FSCK_FORCE_DAYS=$FSCK_FORCE_DAYS LIBERAR_NS=$LIBERAR_NS"
  local mp dev fstype opts decision my_ns p pid ns line cmd tipo seen found=0
  my_ns="$(readlink "$PROC_ROOT/self/ns/mnt" 2>/dev/null || true)"

  while IFS='|' read -r mp dev fstype opts; do
    [[ -n "$mp" ]] || continue
    found=1
    echo "$mp  $dev  $fstype"
    case "$fstype" in
      ext2|ext3|ext4) ;;
      *) echo "   (tipo sem reparo automático)"; continue ;;
    esac
    decision="$(fsck_decision "$dev")"
    echo "   decisão: ${decision%%|*} - ${decision#*|}"
    seen=" "
    for p in "$PROC_ROOT"/[0-9]*; do
      pid="${p##*/}"
      ns="$(readlink "$p/ns/mnt" 2>/dev/null || true)"
      [[ -n "$ns" && "$ns" != "$my_ns" ]] || continue
      line="$(awk -v mp="$mp" '$5==mp {print; exit}' "$p/mountinfo" 2>/dev/null || true)"
      [[ -n "$line" ]] || continue
      [[ "$seen" == *" $ns "* ]] && continue
      seen+="$ns "
      cmd="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null | cut -c1-50)"
      cmd="${cmd% }"
      if [[ "$line" == *master:* || "$line" == *shared:* ]]; then
        tipo="escravo/compartilhado (o umount se propaga)"
      else
        tipo="PRIVADO (impede o fsck)"
      fi
      echo "   outro espaço de montagem: pid $pid ($cmd): $tipo"
    done
  done < <(
    findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null |
      awk -v root="$MNT_ROOT/" 'index($1, root)==1 {print $1 "|" $2 "|" $3 "|" $4}'
  )
  [[ "$found" == "1" ]] || echo "(nenhum ponto de montagem em $MNT_ROOT)"
}

# =============================================================================
# EXECUÇÃO PRINCIPAL (silenciosa no console)
# =============================================================================
load_conf

if [[ "$DIAGNOSTICO" == "1" ]]; then
  diagnostico
  exit 0
fi

if ! acquire_lock; then
  log WARNING "Já existe outra execução em andamento; esta foi ignorada"
  final_ok "outra execução já está em andamento; esta foi ignorada"
  exit 0
fi

# Rotação simples do log (mantém as últimas linhas)
if [[ -f "$LOG_FILE" ]] && (( $(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0) > LOG_MAX_BYTES )); then
  tail -n "$LOG_KEEP_LINES" "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null \
    && mv -f "$LOG_FILE.tmp" "$LOG_FILE"
fi

log INFO "Execução iniciada (cliente=$CLIENTE, fsck=$FSCK_BIN)"

crashplan_stop
clean_trash
backup_fileserver
clean_mail_journal

HARDWARE="$(collect_hardware)"
DISCOS="$(collect_disks)"
PARTICOES="$(collect_partitions)"
REDES="$(collect_network)"
SERVICOS="$(collect_services)"
CRONJOBS="$(collect_cron)"
USUARIOS="$(collect_users)"

FS_REPAIR="[]"
repair_mnt_filesystems
crashplan_start_if_needed

HOSTNAME="$(hostname)"
UUID="$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || true)"
if [[ -z "$UUID" || "$UUID" == "unknown" ]]; then
  MACHINE_ID="$(cat /etc/machine-id 2>/dev/null || true)"
  if [[ -n "$MACHINE_ID" ]]; then
    UUID="machine-id-$MACHINE_ID"
    log WARNING "UUID: product_uuid ilegível; usando machine-id"
  else
    UUID="unknown"
    log WARNING "UUID: nem product_uuid nem machine-id disponíveis"
  fi
fi
DATA="$(date '+%Y-%m-%d %H:%M:%S')"
UPTIME="$(uptime -p 2>/dev/null | sed 's/^up //')"
ULTIMO_BOOT="$(who -b 2>/dev/null | awk '{print $3" "$4}' || echo "")"

JSON="$(
  jq -n \
    --arg cliente "$CLIENTE" \
    --arg hostname "$HOSTNAME" \
    --arg tipo "fileserver" \
    --arg uuid "$UUID" \
    --arg data_coleta "$DATA" \
    --arg uptime "$UPTIME" \
    --arg ultimo_boot "$ULTIMO_BOOT" \
    --argjson hardware "$HARDWARE" \
    --argjson discos "$DISCOS" \
    --argjson particoes "$PARTICOES" \
    --argjson redes "$REDES" \
    --argjson servicos "$SERVICOS" \
    --argjson cron "$CRONJOBS" \
    --argjson usuarios "$USUARIOS" \
    --argjson fs_repair "$FS_REPAIR" \
    '{
      cliente:$cliente, hostname:$hostname, tipo:$tipo, uuid:$uuid,
      data_coleta:$data_coleta, uptime:$uptime, ultimo_boot:$ultimo_boot,
      hardware:$hardware, discos:$discos, particoes:$particoes, redes:$redes,
      servicos:$servicos, cron:$cron, usuarios:$usuarios,
      fs_repair:$fs_repair, smart:[]
    }'
)"

echo "$JSON" | jq -e . >/dev/null 2>&1 || die "JSON inválido"

FILE="$BASE_DIR/${HOSTNAME}_$(date +%Y%m%d_%H%M%S).json"
echo "$JSON" > "$FILE"
log INFO "JSON salvo: $FILE"

# Retenção dos JSONs locais
if (( RETENCAO_JSON_DIAS > 0 )); then
  find "$BASE_DIR" -maxdepth 1 -type f -name '*.json' -mtime +"$RETENCAO_JSON_DIAS" -delete 2>/dev/null || true
fi

# =============================================================================
# ENVIO PARA API (somente resultado final no console)
# =============================================================================
API_OK="false"
LAST_HTTP="(sem)"
LAST_CURL_RC="(sem)"
LAST_BODY_SNIP=""

for i in 1 2 3; do
  log INFO "API: tentativa $i"

  RESPONSE="$(curl -sS --connect-timeout "$API_CONNECT_TIMEOUT" --max-time "$API_MAX_TIME" \
    -w "\n%{http_code}" -X POST "$API_URL" \
    -H "Content-Type: application/json" \
    -d "$JSON" 2>>"$LOG_FILE")"
  CURL_RC=$?

  HTTP_CODE="$(echo "$RESPONSE" | tail -n1)"
  BODY="$(echo "$RESPONSE" | sed '$d')"

  LAST_HTTP="$HTTP_CODE"
  LAST_CURL_RC="$CURL_RC"
  LAST_BODY_SNIP="$(echo "$BODY" | tr '\n' ' ' | cut -c1-200)"

  if [[ $CURL_RC -eq 0 && "$HTTP_CODE" == "200" ]]; then
    API_OK="true"
    log INFO "API OK (HTTP 200). Body(trecho): $LAST_BODY_SNIP"
    break
  else
    log WARNING "API falhou (curl_rc=$CURL_RC HTTP=$HTTP_CODE). Body(trecho): $LAST_BODY_SNIP"
    sleep 5
  fi
done

if [[ "$API_OK" == "true" ]]; then
  final_ok "API OK (HTTP 200). JSON local: $FILE"
  exit 0
else
  final_fail "API FALHOU (curl_rc=$LAST_CURL_RC HTTP=$LAST_HTTP). JSON local: $FILE"
  exit 1
fi
