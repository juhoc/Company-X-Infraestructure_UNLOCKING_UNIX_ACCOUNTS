#!/bin/sh
# ==============================================================================
# Script unificado para auditar, desbloquear y retirar expiración de cuentas.
# Compatible con Linux, Solaris (SunOS) y AIX.
#
# Flujo:
#   1) Lista cuentas bloqueadas y expiradas.
#   2) Desbloquea las bloqueadas y quita expiración a las expiradas.
#   3) Muestra al final el reporte de ambos logs.
# ==============================================================================

set -u

DRY_RUN=0
AUTO_YES=0
SKIP_UNLOCK=0
SKIP_UNEXPIRE=0
MIN_EXPIRED_DAYS=8
SELECTIVE_USERS=""

HOST_NAME="$(uname -n 2>/dev/null || hostname 2>/dev/null || echo unknown_host)"
OS_NAME="$(uname -s)"
FECHA_INICIO="$(date '+%Y-%m-%d %H:%M:%S')"
TIMESTAMP="$(date +%Y%m%d%H%M%S)"

UNLOCK_LOG_FILE="${UNLOCK_LOG_FILE:-/tmp/cuentas_desbloqueadas_${HOST_NAME}_${TIMESTAMP}.log}"
EXP_LOG_FILE="${EXP_LOG_FILE:-/tmp/cuentas_sin_expiracion_${HOST_NAME}_${TIMESTAMP}.log}"
MAIN_LOG_FILE="${LOG_FILE:-/var/log/unlock_accounts.log}"
SHADOW_BACKED_UP=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|-n)
      DRY_RUN=1
      shift
      ;;
    --yes|-y)
      AUTO_YES=1
      shift
      ;;
    --skip-unlock)
      SKIP_UNLOCK=1
      shift
      ;;
    --skip-unexpire)
      SKIP_UNEXPIRE=1
      shift
      ;;
    --days)
      if [ "$#" -lt 2 ]; then
        echo "ERROR: --days requiere un valor numérico." >&2
        exit 1
      fi
      case "$2" in
        *[!0-9]*|"")
          echo "ERROR: --days debe ser un entero positivo: $2" >&2
          exit 1
          ;;
      esac
      MIN_EXPIRED_DAYS="$2"
      shift 2
      ;;
    --unlock-log)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --unlock-log requiere una ruta válida." >&2
        exit 1
      fi
      UNLOCK_LOG_FILE="$2"
      shift 2
      ;;
    --exp-log)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --exp-log requiere una ruta válida." >&2
        exit 1
      fi
      EXP_LOG_FILE="$2"
      shift 2
      ;;
    --log-file)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "ERROR: --log-file requiere una ruta válida." >&2
        exit 1
      fi
      MAIN_LOG_FILE="$2"
      shift 2
      ;;
    --)
      shift
      SELECTIVE_USERS="${SELECTIVE_USERS:+$SELECTIVE_USERS }$*"
      break
      ;;
    -*)
      echo "Opción no reconocida: $1" >&2
      exit 1
      ;;
    *)
      SELECTIVE_USERS="${SELECTIVE_USERS:+$SELECTIVE_USERS }$1"
      shift
      ;;
  esac
done

if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  echo "ERROR: Debes ejecutar este script como root (sudo) para modificar cuentas." >&2
  exit 1
fi

if [ "$DRY_RUN" -eq 0 ]; then
  if ! touch "$MAIN_LOG_FILE" 2>/dev/null; then
    MAIN_LOG_FILE="/tmp/unlock_accounts_${HOST_NAME}_${TIMESTAMP}.log"
    touch "$MAIN_LOG_FILE" 2>/dev/null || {
      echo "ERROR: No se puede crear el log principal." >&2
      exit 1
    }
  fi
  chmod 600 "$MAIN_LOG_FILE" 2>/dev/null || true
fi

log_main() {
  TS="$(date '+%Y-%m-%d %H:%M:%S')"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf "[%s] %s\n" "$TS" "$1"
  else
    printf "[%s] %s\n" "$TS" "$1" | tee -a "$MAIN_LOG_FILE"
  fi
}

log_main_err() {
  TS="$(date '+%Y-%m-%d %H:%M:%S')"
  if [ "$DRY_RUN" -eq 1 ]; then
    printf "[%s] %s\n" "$TS" "$1" >&2
  else
    printf "[%s] %s\n" "$TS" "$1" | tee -a "$MAIN_LOG_FILE" >&2
  fi
}

NOW_EPOCH="$(date +%s)"
NOW_DAYS="$((NOW_EPOCH / 86400))"

is_system_user() {
  u="$1"
  case "$u" in
    root|daemon|bin|sys|adm|lp|uucp|nuucp|smmsp|listen|gdm|webservd|nobody|nobody4|noaccess|sshd|ftp|unknown|_ntp|aiuser|dhcpserv|dladm|ikeuser|netadm|netcfg|xvm)
      return 0
      ;;
  esac

  case "$OS_NAME" in
    Linux)
      uid_val="$(awk -F: -v target="$u" '$1 == target { print $3; exit }' /etc/passwd 2>/dev/null)"
      [ -n "$uid_val" ] && [ "$uid_val" -lt 1000 ] && return 0
      ;;
    SunOS)
      uid_val="$(awk -F: -v target="$u" '$1 == target { print $3; exit }' /etc/passwd 2>/dev/null)"
      [ -n "$uid_val" ] && [ "$uid_val" -lt 100 ] && return 0
      ;;
    AIX)
      uid_val="$(lsuser -a id "$u" 2>/dev/null | awk -F= '{print $2}')"
      [ -n "$uid_val" ] && [ "$uid_val" -lt 200 ] && return 0
      ;;
  esac
  return 1
}

get_candidate_users() {
  if [ -n "$SELECTIVE_USERS" ]; then
    printf '%s\n' $SELECTIVE_USERS | tr ' ' '\n' | awk 'NF && !seen[$0]++'
    return 0
  fi

  case "$OS_NAME" in
    AIX)
      awk -F: '$1 != "root" && $1 != "nobody" && $3 >= 200 {print $1}' /etc/passwd
      ;;
    Linux|SunOS)
      awk -F: '$1 != "root" && $1 != "nobody" && $3 >= 1000 {print $1}' /etc/passwd
      ;;
    *)
      log_main_err "Sistema operativo no soportado: $OS_NAME"
      exit 2
      ;;
  esac
}

tiene_hash_shadow() {
  USR="$1"
  if [ ! -r /etc/shadow ]; then
    echo "unknown"
    return
  fi
  SHADOW_PASS="$(awk -F: -v u="$USR" '$1 == u {print $2; exit}' /etc/shadow 2>/dev/null)"
  CLEAN_PASS="$(printf "%s" "$SHADOW_PASS" | sed 's/^[!]*//')"
  case "$CLEAN_PASS" in
    ""|"*"|"LK"|"NP")
      echo "no"
      ;;
    *)
      echo "yes"
      ;;
  esac
}

contar_fallos_faillock() {
  faillock --user "$1" 2>/dev/null \
    | grep -E '^[[:space:]]*[0-9]{4}-|^[[:space:]]*[^[:space:]]+[[:space:]]+[0-9]{4}-' \
    | wc -l | tr -d ' '
}

backup_shadow_once() {
  if [ "$SHADOW_BACKED_UP" -eq 0 ] && [ -f /etc/shadow ]; then
    cp -p /etc/shadow "/etc/shadow.bak.${TIMESTAMP}" || return 1
    SHADOW_BACKED_UP=1
    log_main "[i] Respaldo creado: /etc/shadow.bak.${TIMESTAMP}"
  fi
  return 0
}

clear_shadow_all_expirations() {
  target_u="$1"
  [ -r /etc/shadow ] && [ -w /etc/shadow ] || return 1
  backup_shadow_once || return 1

  tmp_file="/etc/shadow.tmp.$$"
  awk -F: -v OFS=: -v target="$target_u" '
    $1 == target { $5 = ""; $8 = "" }
    { print }
  ' /etc/shadow > "$tmp_file" || { rm -f "$tmp_file"; return 1; }

  cat "$tmp_file" > /etc/shadow
  rc=$?
  rm -f "$tmp_file"
  return "$rc"
}

ymd_to_days() {
  ymd="$1"
  case "$ymd" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac

  if date -u -d "$ymd" +%s >/dev/null 2>&1; then
    ep="$(date -u -d "$ymd" +%s)"
    echo "$((ep / 86400))"
    return 0
  fi

  y="${ymd%%-*}"; rest="${ymd#*-}"; m="${rest%%-*}"; d="${rest#*-}"
  y="$(expr "$y" + 0)"; m="$(expr "$m" + 0)"; d="$(expr "$d" + 0)"
  if [ "$m" -le 2 ]; then
    y="$((y - 1))"; m="$((m + 12))"
  fi
  era="$((y >= 0 ? y / 400 : (y - 399) / 400))"
  yoe="$((y - era * 400))"
  doy="$(((153 * (m - 3) + 2) / 5 + d - 1))"
  doe="$((yoe * 365 + yoe / 4 - yoe / 100 + doy))"
  echo "$((era * 146097 + doe - 719468))"
}

detectar_bloqueo_usuario() {
  USUARIO="$1"
  MOTIVO=""

  if ! getent passwd "$USUARIO" >/dev/null 2>&1 && ! grep -q "^${USUARIO}:" /etc/passwd 2>/dev/null; then
    return 1
  fi

  case "$OS_NAME" in
    Linux)
      STATUS_PW="$(passwd -S "$USUARIO" 2>/dev/null | awk '{print $2}')"
      HAS_HASH="$(tiene_hash_shadow "$USUARIO")"
      case "$STATUS_PW" in
        L*|LK*)
          if [ "$HAS_HASH" = "no" ]; then
            MOTIVO="passwd_locked_no_hash($STATUS_PW)"
          else
            MOTIVO="passwd_locked($STATUS_PW)"
          fi
          ;;
      esac

      if command -v pam_tally2 >/dev/null 2>&1; then
        CNT="$(pam_tally2 --user "$USUARIO" 2>/dev/null | awk 'NR>1 && NF>=2 {print $2; exit}')"
        [ -n "$CNT" ] && [ "$CNT" -gt 0 ] 2>/dev/null && MOTIVO="${MOTIVO:+$MOTIVO, }pam_tally2_failures=$CNT"
      elif command -v pam_tally >/dev/null 2>&1; then
        CNT="$(pam_tally --user "$USUARIO" 2>/dev/null | awk 'NR>1 && NF>=2 {print $2; exit}')"
        [ -n "$CNT" ] && [ "$CNT" -gt 0 ] 2>/dev/null && MOTIVO="${MOTIVO:+$MOTIVO, }pam_tally_failures=$CNT"
      fi

      if command -v faillock >/dev/null 2>&1; then
        FL="$(contar_fallos_faillock "$USUARIO")"
        [ -n "$FL" ] && [ "$FL" -gt 0 ] 2>/dev/null && MOTIVO="${MOTIVO:+$MOTIVO, }pam_faillock_records=$FL"
      fi
      ;;

    SunOS)
      STATUS_PW="$(passwd -s "$USUARIO" 2>/dev/null | awk '{print $2}')"
      case "$STATUS_PW" in
        LK*|L*) MOTIVO="passwd_locked($STATUS_PW)" ;;
      esac
      ;;

    AIX)
      LOCKED_ATTR="$(lsuser -a account_locked "$USUARIO" 2>/dev/null | awk -F'account_locked=' '{print $2}' | awk '{print $1}')"
      [ "$LOCKED_ATTR" = "true" ] && MOTIVO="account_locked=true"

      FAIL_AIX="$(lssec -f /etc/security/lastlog -s "$USUARIO" -a unsuccessful_login_count 2>/dev/null | awk -F'unsuccessful_login_count=' '{print $2}' | awk '{print $1}')"
      [ -n "$FAIL_AIX" ] && [ "$FAIL_AIX" -gt 0 ] 2>/dev/null && MOTIVO="${MOTIVO:+$MOTIVO, }unsuccessful_login_count=$FAIL_AIX"
      ;;
  esac

  if [ -n "$MOTIVO" ]; then
    printf "%s|%s\n" "$USUARIO" "$MOTIVO"
    return 0
  fi
  return 1
}

detectar_expiracion_usuario() {
  u="$1"
  detail=""

  case "$OS_NAME" in
    Linux|SunOS)
      shadow_line=""
      if [ -r /etc/shadow ]; then
        shadow_line="$(awk -F: -v target="$u" '$1 == target { print; exit }' /etc/shadow)"
      elif [ "$OS_NAME" = "Linux" ] && command -v getent >/dev/null 2>&1; then
        shadow_line="$(getent shadow "$u" 2>/dev/null || true)"
      fi
      [ -z "$shadow_line" ] && return 1

      f5="$(printf '%s' "$shadow_line" | awk -F: '{print $5}')"
      f8="$(printf '%s' "$shadow_line" | awk -F: '{print $8}')"

      case "$f8" in
        *[!0-9]*|"") ;;
        *)
          age_days="$((NOW_DAYS - f8))"
          if [ "$age_days" -gt "$MIN_EXPIRED_DAYS" ]; then
            detail="cuenta_exp_day=${f8} (hace ${age_days} días)"
          fi
          ;;
      esac

      case "$f5" in
        *[!0-9]*|"") ;;
        *)
          if [ "$f5" -gt "$MIN_EXPIRED_DAYS" ]; then
            detail="${detail:+$detail, }pwd_max=${f5} días"
          fi
          ;;
      esac
      ;;

    AIX)
      line="$(lsuser -a expires maxage "$u" 2>/dev/null | awk 'NR==2')"
      exp_raw="$(printf '%s' "$line" | sed -n 's/.*expires=\([^ ]*\).*/\1/p')"
      max_weeks="$(printf '%s' "$line" | sed -n 's/.*maxage=\([^ ]*\).*/\1/p')"

      if [ -n "$exp_raw" ] && [ "$exp_raw" != "0" ] && [ "$exp_raw" != "0000000000" ]; then
        case "$exp_raw" in
          [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
            rest="${exp_raw#??}"; mm="${exp_raw%"$rest"}"; dd="${rest%??????}"; yy="${exp_raw#????????}"
            if [ "$yy" -ge 70 ]; then yyyy="19${yy}"; else yyyy="20${yy}"; fi
            exp_d="$(ymd_to_days "${yyyy}-${mm}-${dd}" 2>/dev/null || echo "")"
            if [ -n "$exp_d" ]; then
              age_days="$((NOW_DAYS - exp_d))"
              [ "$age_days" -gt "$MIN_EXPIRED_DAYS" ] && detail="expires=${yyyy}-${mm}-${dd} (hace ${age_days} días)"
            fi
            ;;
        esac
      fi

      case "$max_weeks" in
        *[!0-9]*|"") ;;
        *)
          if [ "$max_weeks" -gt 0 ]; then
            max_days="$((max_weeks * 7))"
            [ "$max_days" -gt "$MIN_EXPIRED_DAYS" ] && detail="${detail:+$detail, }maxage=${max_weeks} sem (${max_days} días)"
          fi
          ;;
      esac
      ;;
  esac

  if [ -n "$detail" ]; then
    printf "%s|%s\n" "$u" "$detail"
    return 0
  fi
  return 1
}

desbloquear_usuario() {
  USUARIO="$1"
  MOTIVO_ACTUAL="$2"
  RC=0
  ALGO_APLICADO=0

  # Omitir desbloqueo de cuentas del SO solo cuando no se indicaron usuarios específicos
  if [ -z "$SELECTIVE_USERS" ] && is_system_user "$USUARIO"; then
    log_main "    [i] Cuenta de sistema '$USUARIO' omitida en desbloqueo."
    return 2
  fi

  case "$OS_NAME" in
    Linux)
      HAS_HASH="$(tiene_hash_shadow "$USUARIO")"
      case "$MOTIVO_ACTUAL" in
        *passwd_locked_no_hash*)
          log_main "    [i] Cuenta '$USUARIO' sin hash en /etc/shadow; se omite passwd -u."
          ;;
        *passwd_locked*)
          if [ "$HAS_HASH" = "no" ]; then
            log_main "    [i] Cuenta '$USUARIO' sin hash en /etc/shadow; se omite passwd -u."
          else
            PW_OUT="$(passwd -u "$USUARIO" 2>&1)"; PW_RC=$?
            if [ "$PW_RC" -eq 0 ]; then
              ALGO_APLICADO=1
            else
              case "$PW_OUT" in
                *"unlocked password would be empty"*|*"Unsafe operation"*)
                  log_main "    [i] passwd -u omitido por seguridad en '$USUARIO'."
                  ;;
                *)
                  log_main_err "    [!] passwd -u falló en '$USUARIO': $PW_OUT"
                  RC="$PW_RC"
                  ;;
              esac
            fi
          fi
          ;;
      esac

      if command -v pam_tally2 >/dev/null 2>&1; then
        pam_tally2 --user "$USUARIO" --reset >/dev/null 2>&1 && ALGO_APLICADO=1 || RC=$?
      elif command -v pam_tally >/dev/null 2>&1; then
        pam_tally --user "$USUARIO" --reset >/dev/null 2>&1 && ALGO_APLICADO=1 || RC=$?
      fi

      if command -v faillock >/dev/null 2>&1; then
        if faillock --user "$USUARIO" --reset >/dev/null 2>&1; then
          ALGO_APLICADO=1
        else
          RESTANTES="$(contar_fallos_faillock "$USUARIO")"
          if [ "${RESTANTES:-0}" -eq 0 ]; then
            ALGO_APLICADO=1
          else
            RC=1
          fi
        fi
      fi

      command -v faillog >/dev/null 2>&1 && faillog -u "$USUARIO" -r >/dev/null 2>&1 || true
      ;;

    SunOS)
      passwd -u "$USUARIO" >/dev/null 2>&1 && ALGO_APLICADO=1 || RC=$?
      ;;

    AIX)
      chuser account_locked=false "$USUARIO" >/dev/null 2>&1 && ALGO_APLICADO=1 || RC=$?
      chsec -f /etc/security/lastlog -s "$USUARIO" -a unsuccessful_login_count=0 >/dev/null 2>&1 && ALGO_APLICADO=1 || RC=$?
      command -v pwdadm >/dev/null 2>&1 && pwdadm -c "$USUARIO" >/dev/null 2>&1 || true
      ;;
  esac

  [ "$RC" -eq 0 ] && [ "$ALGO_APLICADO" -eq 1 ]
}

quitar_expiracion_usuario() {
  u="$1"
  case "$OS_NAME" in
    Linux)
      if command -v chage >/dev/null 2>&1; then
        chage -M -1 -E -1 "$u" >/dev/null 2>&1 || true
      else
        command -v passwd >/dev/null 2>&1 && passwd -x -1 "$u" >/dev/null 2>&1 || true
        command -v usermod >/dev/null 2>&1 && usermod -e -1 "$u" >/dev/null 2>&1 || true
      fi
      rem="$(awk -F: -v target="$u" '$1 == target { print $5 ":" $8; exit }' /etc/shadow 2>/dev/null)"
      [ "$rem" != ":" ] && { clear_shadow_all_expirations "$u" || return 1; }
      rem="$(awk -F: -v target="$u" '$1 == target { print $5 ":" $8; exit }' /etc/shadow 2>/dev/null)"
      [ "$rem" = ":" ]
      ;;
    SunOS)
      command -v passwd >/dev/null 2>&1 && passwd -x -1 "$u" >/dev/null 2>&1 || true
      rem="$(awk -F: -v target="$u" '$1 == target { print $5 ":" $8; exit }' /etc/shadow 2>/dev/null)"
      [ "$rem" != ":" ] && { clear_shadow_all_expirations "$u" || return 1; }
      rem="$(awk -F: -v target="$u" '$1 == target { print $5 ":" $8; exit }' /etc/shadow 2>/dev/null)"
      [ "$rem" = ":" ]
      ;;
    AIX)
      chuser expires=0 maxage=0 "$u" || return 1
      command -v pwdadm >/dev/null 2>&1 && pwdadm -c "$u" >/dev/null 2>&1 || true
      rem_exp="$(lsuser -a expires "$u" 2>/dev/null | awk -F= '{print $2}')"
      rem_max="$(lsuser -a maxage "$u" 2>/dev/null | awk -F= '{print $2}')"
      { [ -z "$rem_exp" ] || [ "$rem_exp" = "0" ]; } && { [ -z "$rem_max" ] || [ "$rem_max" = "0" ]; }
      ;;
  esac
}

init_log_header() {
  log_path="$1"
  titulo="$2"
  {
    echo "=================================================================="
    echo "$titulo"
    echo "Fecha/Hora : $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "Host       : $HOST_NAME"
    echo "SO         : $OS_NAME"
    echo "=================================================================="
  } > "$log_path"
}

append_log_entry() {
  log_path="$1"
  estado="$2"
  usuario="$3"
  detalle="$4"
  printf '[%s] [%s] host=%s os=%s user=%s detail="%s"\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" \
    "$estado" \
    "$HOST_NAME" \
    "$OS_NAME" \
    "$usuario" \
    "$detalle" >> "$log_path"
}

# ==============================================================================
# PASO 1: Generar primero la lista de cuentas bloqueadas y expiradas
# ==============================================================================
CANDIDATES="$(get_candidate_users)"
TMP_BLOQ="/tmp/bloq_$$.list"
TMP_EXP="/tmp/exp_$$.list"
: > "$TMP_BLOQ"
: > "$TMP_EXP"

log_main "=== Inicio ($FECHA_INICIO) | Host: $HOST_NAME | SO: $OS_NAME | Umbral: >${MIN_EXPIRED_DAYS}d ==="

for u in $CANDIDATES; do
  if [ -z "$SELECTIVE_USERS" ] && is_system_user "$u"; then
    continue
  fi
  if [ "$SKIP_UNLOCK" -eq 0 ]; then
    detectar_bloqueo_usuario "$u" >> "$TMP_BLOQ" || true
  fi
  if [ "$SKIP_UNEXPIRE" -eq 0 ]; then
    detectar_expiracion_usuario "$u" >> "$TMP_EXP" || true
  fi
done

BLOQ_CNT="$(wc -l < "$TMP_BLOQ" | tr -d ' ')"
EXP_CNT="$(wc -l < "$TMP_EXP" | tr -d ' ')"

echo "=================================================================="
echo "LISTA PREVIA DE CUENTAS"
echo "=================================================================="
echo "[1/2] Cuentas bloqueadas ($BLOQ_CNT):"
if [ "$BLOQ_CNT" -gt 0 ]; then
  awk -F'|' '{ printf "  - %s | %s\n", $1, $2 }' "$TMP_BLOQ"
else
  echo "  (Ninguna)"
fi

echo ""
echo "[2/2] Cuentas expiradas / con expiración > $MIN_EXPIRED_DAYS días ($EXP_CNT):"
if [ "$EXP_CNT" -gt 0 ]; then
  awk -F'|' '{ printf "  - %s | %s\n", $1, $2 }' "$TMP_EXP"
else
  echo "  (Ninguna)"
fi
echo "=================================================================="

if [ "$BLOQ_CNT" -eq 0 ] && [ "$EXP_CNT" -eq 0 ]; then
  rm -f "$TMP_BLOQ" "$TMP_EXP"
  log_main "No hay cuentas bloqueadas ni expiradas para procesar."
  exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
  rm -f "$TMP_BLOQ" "$TMP_EXP"
  echo "Modo --dry-run: no se aplicaron cambios."
  exit 0
fi

if [ "$AUTO_YES" -eq 0 ]; then
  printf "¿Proceder con el DESBLOQUEO y RETIRO DE EXPIRACIÓN de las cuentas listadas? [s/N]: "
  read -r ans
  case "$ans" in
    [sS]|[sS][iI]|[yY]|[yY][eE][sS]) ;;
    *)
      rm -f "$TMP_BLOQ" "$TMP_EXP"
      echo "Operación cancelada."
      exit 0
      ;;
  esac
fi

# ==============================================================================
# PASO 2: Quitar bloqueo y quitar expiración (registrando cada log)
# ==============================================================================
init_log_header "$UNLOCK_LOG_FILE" "LOG DE CUENTAS DESBLOQUEADAS"
init_log_header "$EXP_LOG_FILE"    "LOG DE CUENTAS RETIRADAS DE EXPIRACION"

ERR_TOTAL=0
UNLOCK_OK=0
UNLOCK_SKIP=0
UNLOCK_ERR=0
EXP_OK=0
EXP_ERR=0

if [ "$SKIP_UNLOCK" -eq 0 ] && [ "$BLOQ_CNT" -gt 0 ]; then
  log_main "--- Desbloqueando cuentas ---"
  while IFS='|' read -r u motivo; do
    [ -z "$u" ] && continue
    desbloquear_usuario "$u" "$motivo"
    rc_unlock=$?
    if [ "$rc_unlock" -eq 0 ]; then
      log_main "  [OK] Desbloqueada: $u"
      append_log_entry "$UNLOCK_LOG_FILE" "OK" "$u" "$motivo"
      UNLOCK_OK=$((UNLOCK_OK + 1))
    elif [ "$rc_unlock" -eq 2 ]; then
      log_main "  [OMITIDA_SO] Desbloqueo omitido: $u"
      append_log_entry "$UNLOCK_LOG_FILE" "OMITIDA_SO" "$u" "$motivo"
      UNLOCK_SKIP=$((UNLOCK_SKIP + 1))
    else
      log_main_err "  [ERROR] No se pudo desbloquear: $u"
      append_log_entry "$UNLOCK_LOG_FILE" "ERROR" "$u" "$motivo"
      UNLOCK_ERR=$((UNLOCK_ERR + 1))
      ERR_TOTAL=$((ERR_TOTAL + 1))
    fi
  done < "$TMP_BLOQ"
else
  echo "Sin cuentas desbloqueadas en esta ejecución." >> "$UNLOCK_LOG_FILE"
fi

if [ "$SKIP_UNEXPIRE" -eq 0 ] && [ "$EXP_CNT" -gt 0 ]; then
  log_main "--- Quitando expiración de cuentas ---"
  while IFS='|' read -r u detalle; do
    [ -z "$u" ] && continue
    if quitar_expiracion_usuario "$u"; then
      log_main "  [OK] Expiración removida: $u"
      append_log_entry "$EXP_LOG_FILE" "OK" "$u" "$detalle"
      EXP_OK=$((EXP_OK + 1))
    else
      log_main_err "  [ERROR] No se pudo quitar expiración: $u"
      append_log_entry "$EXP_LOG_FILE" "ERROR" "$u" "$detalle"
      EXP_ERR=$((EXP_ERR + 1))
      ERR_TOTAL=$((ERR_TOTAL + 1))
    fi
  done < "$TMP_EXP"
else
  echo "Sin cuentas retiradas de expiración en esta ejecución." >> "$EXP_LOG_FILE"
fi

{
  echo "=================================================================="
  echo "RESUMEN: OK=$UNLOCK_OK | OMITIDA_SO=$UNLOCK_SKIP | ERROR=$UNLOCK_ERR"
  echo "=================================================================="
} >> "$UNLOCK_LOG_FILE"

{
  echo "=================================================================="
  echo "RESUMEN: OK=$EXP_OK | ERROR=$EXP_ERR"
  echo "=================================================================="
} >> "$EXP_LOG_FILE"

rm -f "$TMP_BLOQ" "$TMP_EXP"

# ==============================================================================
# PASO 3: Mostrar al final el reporte de cada log (desbloqueadas y expiradas)
# ==============================================================================
echo ""
echo "##################################################################"
echo "REPORTE FINAL DE LOGS"
echo "##################################################################"
echo ""
echo ">>> LOG 1 - CUENTAS DESBLOQUEADAS ($UNLOCK_LOG_FILE) <<<"
cat "$UNLOCK_LOG_FILE"
echo ""
echo ">>> LOG 2 - CUENTAS RETIRADAS DE EXPIRACIÓN ($EXP_LOG_FILE) <<<"
cat "$EXP_LOG_FILE"
echo ""
echo "Log general: $MAIN_LOG_FILE | Errores totales: $ERR_TOTAL"

[ "$ERR_TOTAL" -gt 0 ] && exit 1
exit 0
```[cite: 2]

### Verificación rápida
1. Ejecuta una prueba segura con `./desbloqueo_expiracion.sh --dry-run` y revisa que cuentas del SO (por ejemplo, debajo de UID 1000 en Linux, 100 en SunOS o 200 en AIX) no aparezcan listadas.
2. Si necesitas forzar una revisión puntual sobre una cuenta específica, pásala como argumento (`./desbloqueo_expiracion.sh --dry-run cuenta_x`) y valida en la salida que sí entra al flujo.