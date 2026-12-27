#!/usr/bin/env bash
set -uo pipefail

# ==============================================================================
# INSTALADOR AUTOMATIZADO DE SERVIDOR DE E-MAIL (VPS) - VERSAO CONSOLIDADA
# Postfix + Dovecot (2.3/2.4) + OpenDKIM + Certbot + Warm-up Duplo + Painel Web
# Microsoft -> SMTP2GO/Resend | Demais -> VPS Direto
# Criado por Gilliardson SWy
# ==============================================================================

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Erro: execute este script como root (ex.: sudo bash $0)." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

CONFIG_FILE="/root/mail-setup.conf"
BOUNCE_FILE="/root/bounces.txt"
TMP_DIR="$(mktemp -d /tmp/mail-setup.XXXXXX)"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

trim() {
  local s="${1-}"
  s="${s//$'\r'/}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

mask_key() {
  local k="${1-}"
  if [[ -z "$k" ]]; then
    printf '%s' "nao informada"
  elif [[ "${#k}" -le 10 ]]; then
    printf '%s' "informada (${#k} chars)"
  else
    printf '%s' "${k:0:7}...${k: -4} (${#k} chars)"
  fi
}

to_lower() {
  printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]'
}

is_valid_ipv4() {
  local ip="$1"
  local IFS='.'
  local -a octets
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -ra octets <<< "$ip"
  [[ "${#octets[@]}" -eq 4 ]] || return 1
  local o
  for o in "${octets[@]}"; do
    [[ "$o" =~ ^0[0-9]+$ ]] && return 1
    (( o >= 0 && o <= 255 )) || return 1
  done
  return 0
}

is_valid_domain() {
  local d="$1"
  [[ -n "$d" && "$d" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]
}

read_or_exit() {
  local __var_name="$1"
  local __prompt="$2"
  local __silent="${3:-0}"
  local __val=""
  if [[ "$__silent" == "1" ]]; then
    if [[ -r /dev/tty ]]; then
      if ! read -rsp "$__prompt" __val </dev/tty; then
        echo >&2
        echo "Erro: entrada encerrada inesperadamente (EOF)." >&2
        exit 1
      fi
    else
      if ! read -rsp "$__prompt" __val; then
        echo >&2
        echo "Erro: entrada encerrada inesperadamente (EOF)." >&2
        exit 1
      fi
    fi
    echo
  else
    if [[ -r /dev/tty ]]; then
      if ! read -rp "$__prompt" __val </dev/tty; then
        echo >&2
        echo "Erro: entrada encerrada inesperadamente (EOF)." >&2
        exit 1
      fi
    else
      if ! read -rp "$__prompt" __val; then
        echo >&2
        echo "Erro: entrada encerrada inesperadamente (EOF)." >&2
        exit 1
      fi
    fi
  fi
  printf -v "$__var_name" '%s' "$__val"
}

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

gen_pass() {
  openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 16 || echo "ChangeMe$(date +%s)"
}
DEFAULT_MAIL_PASS="${DEFAULT_MAIL_PASS:-$(gen_pass)}"
PANEL_PORT="${PANEL_PORT:-8088}"
PANEL_USER="${PANEL_USER:-admin}"
PANEL_PASS="${PANEL_PASS:-$(gen_pass)}"
PRIMARY_HOST="${PRIMARY_HOST:-mail.smtp2go.com}"
PRIMARY_PORT="${PRIMARY_PORT:-587}"
BACKUP_HOST="${BACKUP_HOST:-smtp.resend.com}"
BACKUP_PORT="${BACKUP_PORT:-587}"
BACKUP_SMTP_USER="${BACKUP_SMTP_USER:-resend}"

echo "============================================================"
echo "  INSTALADOR AUTOMATIZADO DE SERVIDOR DE E-MAIL (VPS)"
echo "  Postfix + Dovecot + OpenDKIM + Certbot + Warm-up Duplo"
echo "  Microsoft -> SMTP2GO/Resend | Demais -> VPS Direto"
echo "  Painel Web Completo (Abas, Status VPS/Relays & Controles)"
echo "  Criado por Gilliardson SWy"
echo "============================================================"
echo

DETECTED_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1 || true)"
if [[ -z "${DETECTED_IP:-}" ]] || ! is_valid_ipv4 "$DETECTED_IP"; then
  DETECTED_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
fi
SERVER_IP="${SERVER_IP:-$DETECTED_IP}"
while ! is_valid_ipv4 "${SERVER_IP:-}"; do
  read_or_exit SERVER_IP "IP publico IPv4 da VPS (nao detectado automaticamente): "
  SERVER_IP="$(trim "$SERVER_IP")"
done

IFS='|' read -r -a PREV_DOMS <<< "${DOMAINS_LIST:-${DOMAIN:-}}"
IFS='|' read -r -a PREV_KEYS <<< "${DYNADOT_KEYS_LIST:-}"
IFS='|' read -r -a PREV_MODES <<< "${DYNADOT_MODES_LIST:-}"

DEF_NUM="1"
if [[ "${#PREV_DOMS[@]}" -ge 1 && -n "${PREV_DOMS[0]:-}" ]]; then
  DEF_NUM="${#PREV_DOMS[@]}"
fi

NUM_DOMAINS="$DEF_NUM"
while true; do
  read_or_exit NUM_DOMAINS "1) Quantos dominios deseja configurar? [1-5, padrao ${DEF_NUM}]: "
  NUM_DOMAINS="$(trim "${NUM_DOMAINS:-$DEF_NUM}")"
  if [[ "$NUM_DOMAINS" =~ ^[1-5]$ ]]; then
    break
  fi
  echo "   Informe um numero inteiro entre 1 e 5."
done

DOMAINS=()
declare -A DOMAIN_LABELS
declare -A DYNADOT_KEYS
declare -A DYNADOT_ACCOUNT_NOTES

echo
echo "--- Cadastro Organizado dos Dominios e API Keys Dynadot ---"
for idx in $(seq 1 "$NUM_DOMAINS"); do
  arr_i=$((idx - 1))
  dom_label="dominio${idx}"
  def_d="${PREV_DOMS[$arr_i]:-}"
  def_k="${PREV_KEYS[$arr_i]:-}"
  while true; do
    if [[ -n "$def_d" ]]; then
      read_or_exit D_IN "   [${dom_label}] Nome do dominio #${idx} [${def_d}]: "
      D_IN="${D_IN:-$def_d}"
    else
      read_or_exit D_IN "   [${dom_label}] Informe o nome do dominio #${idx} (ex: seudominio.com): "
    fi
    D_IN="$(to_lower "$(trim "$D_IN")")"
    D_IN="${D_IN%.}"
    if ! is_valid_domain "$D_IN"; then
      echo "   Informe um dominio valido para ${dom_label}."
      continue
    fi
    DUP=0
    for existing_d in "${DOMAINS[@]+"${DOMAINS[@]}"}"; do
      if [[ "$existing_d" == "$D_IN" ]]; then
        DUP=1
        break
      fi
    done
    if [[ "$DUP" -eq 1 ]]; then
      echo "   Dominio '${D_IN}' ja informado. Digite outro."
      continue
    fi
    DOMAINS+=("$D_IN")
    DOMAIN_LABELS["$D_IN"]="$dom_label"
    break
  done

  if [[ "$idx" -eq 1 ]]; then
    if [[ -n "$def_k" ]]; then
      read_or_exit DYN_KEY_IN "   [${dom_label} - ${D_IN}] Production API Key da Dynadot [Enter = manter atual]: " 1
      DYN_KEY_IN="$(trim "${DYN_KEY_IN:-$def_k}")"
    else
      read_or_exit DYN_KEY_IN "   [${dom_label} - ${D_IN}] Production API Key da Dynadot (Enter para pular): " 1
      DYN_KEY_IN="$(trim "$DYN_KEY_IN")"
    fi
    DYNADOT_KEYS["$D_IN"]="$DYN_KEY_IN"
    if [[ -n "$DYN_KEY_IN" ]]; then
      DYNADOT_ACCOUNT_NOTES["$D_IN"]="Conta principal (dominio1)"
    else
      DYNADOT_ACCOUNT_NOTES["$D_IN"]="Nao configurada"
    fi
  else
    FIRST_DOM="${DOMAINS[0]}"
    FIRST_DYN_KEY="${DYNADOT_KEYS[$FIRST_DOM]:-}"
    read_or_exit SAME_ACC "   [${dom_label} - ${D_IN}] Este dominio esta na MESMA conta Dynadot do dominio1 (${FIRST_DOM})? [S/n]: "
    SAME_ACC="$(to_lower "$(trim "${SAME_ACC:-s}")")"
    if [[ "$SAME_ACC" == "s" || "$SAME_ACC" == "sim" || "$SAME_ACC" == "y" || "$SAME_ACC" == "yes" || -z "$SAME_ACC" ]]; then
      DYNADOT_KEYS["$D_IN"]="${FIRST_DYN_KEY:-$def_k}"
      if [[ -n "${DYNADOT_KEYS[$D_IN]}" ]]; then
        DYNADOT_ACCOUNT_NOTES["$D_IN"]="Mesma conta do dominio1 (${FIRST_DOM})"
      else
        DYNADOT_ACCOUNT_NOTES["$D_IN"]="Mesma conta do dominio1 (API Key nao informada)"
      fi
    else
      if [[ -n "$def_k" ]]; then
        read_or_exit DYN_KEY_IN "   [${dom_label} - ${D_IN}] Production API Key da Dynadot [Enter = manter atual]: " 1
        DYN_KEY_IN="$(trim "${DYN_KEY_IN:-$def_k}")"
      else
        read_or_exit DYN_KEY_IN "   [${dom_label} - ${D_IN}] Production API Key da Dynadot especifica para ${D_IN} (Enter para pular): " 1
        DYN_KEY_IN="$(trim "$DYN_KEY_IN")"
      fi
      DYNADOT_KEYS["$D_IN"]="$DYN_KEY_IN"
      if [[ -n "$DYN_KEY_IN" ]]; then
        DYNADOT_ACCOUNT_NOTES["$D_IN"]="Conta Dynadot propria (${dom_label})"
      else
        DYNADOT_ACCOUNT_NOTES["$D_IN"]="Conta diferente (API Key nao informada)"
      fi
    fi
  fi
  echo
done

ACTIVE_DOMAIN_COUNT="${#DOMAINS[@]}"
PRIMARY_DOMAIN="${DOMAINS[0]}"
PRIMARY_MAIL_HOST="mail.${PRIMARY_DOMAIN}"
ADMIN_EMAIL="contato@${PRIMARY_DOMAIN}"

DEF_S2GO_API="${PRIMARY_API_KEY:-}"
DEF_S2GO_USER="${PRIMARY_SMTP_USER:-}"
DEF_S2GO_PASS="${PRIMARY_SMTP_PASS:-}"
PRIMARY_ENABLED="no"
PRIMARY_API_KEY=""
PRIMARY_SMTP_USER=""
PRIMARY_SMTP_PASS=""

while true; do
  if [[ -n "$DEF_S2GO_API" ]]; then
    read_or_exit PRIMARY_API_KEY "2a) API Key do SMTP2GO [Enter = manter atual]: " 1
    PRIMARY_API_KEY="$(trim "${PRIMARY_API_KEY:-$DEF_S2GO_API}")"
  else
    read_or_exit PRIMARY_API_KEY "2a) API Key do SMTP2GO (ex: api-... para DNS/API | Enter para pular): " 1
    PRIMARY_API_KEY="$(trim "$PRIMARY_API_KEY")"
  fi
  if [[ -z "$PRIMARY_API_KEY" ]]; then
    break
  elif [[ "$PRIMARY_API_KEY" =~ ^api-[A-Za-z0-9_-]{16,}$ ]]; then
    break
  else
    echo "   Aviso: formato inesperado para API Key do SMTP2GO (${#PRIMARY_API_KEY} chars)."
    read_or_exit RETRY_S2GO "   Redigitar API Key do SMTP2GO? [S/n]: "
    RETRY_S2GO="$(to_lower "$(trim "${RETRY_S2GO:-s}")")"
    if [[ "$RETRY_S2GO" == "n" || "$RETRY_S2GO" == "nao" ]]; then
      break
    fi
  fi
done

if [[ -n "$DEF_S2GO_USER" ]]; then
  read_or_exit PRIMARY_SMTP_USER "2b) SMTP Username do SMTP2GO [${DEF_S2GO_USER}]: "
  PRIMARY_SMTP_USER="$(trim "${PRIMARY_SMTP_USER:-$DEF_S2GO_USER}")"
else
  read_or_exit PRIMARY_SMTP_USER "2b) SMTP Username do SMTP2GO (Sending > SMTP Users | Enter para pular SMTP): "
  PRIMARY_SMTP_USER="$(trim "$PRIMARY_SMTP_USER")"
fi

if [[ -n "$PRIMARY_SMTP_USER" ]]; then
  while true; do
    if [[ -n "$DEF_S2GO_PASS" ]]; then
      read_or_exit PRIMARY_SMTP_PASS "2c) SMTP Password do SMTP2GO [Enter = manter atual]: " 1
      PRIMARY_SMTP_PASS="$(trim "${PRIMARY_SMTP_PASS:-$DEF_S2GO_PASS}")"
    else
      read_or_exit PRIMARY_SMTP_PASS "2c) SMTP Password do SMTP2GO (Sending > SMTP Users): " 1
      PRIMARY_SMTP_PASS="$(trim "$PRIMARY_SMTP_PASS")"
    fi
    if [[ -n "$PRIMARY_SMTP_PASS" ]]; then
      PRIMARY_ENABLED="yes"
      break
    fi
    echo "   SMTP Password nao pode ficar vazio quando SMTP Username e informado."
    read_or_exit RETRY_PW "   Tentar novamente? [S/n]: "
    RETRY_PW="$(to_lower "$(trim "${RETRY_PW:-s}")")"
    if [[ "$RETRY_PW" == "n" || "$RETRY_PW" == "nao" ]]; then
      PRIMARY_SMTP_USER=""
      break
    fi
  done
fi

DEF_RESEND_API="${BACKUP_API_KEY:-}"
BACKUP_ENABLED="no"
BACKUP_API_KEY=""
BACKUP_SMTP_PASS=""

while true; do
  if [[ -n "$DEF_RESEND_API" ]]; then
    read_or_exit BACKUP_API_KEY "3) API Key do Resend [Enter = manter atual]: " 1
    BACKUP_API_KEY="$(trim "${BACKUP_API_KEY:-$DEF_RESEND_API}")"
  else
    read_or_exit BACKUP_API_KEY "3) API Key do Resend (comeca com re_ | Enter para pular): " 1
    BACKUP_API_KEY="$(trim "$BACKUP_API_KEY")"
  fi
  if [[ -z "$BACKUP_API_KEY" ]]; then
    break
  elif [[ "$BACKUP_API_KEY" == re_* ]]; then
    BACKUP_ENABLED="yes"
    BACKUP_SMTP_PASS="$BACKUP_API_KEY"
    break
  else
    echo "   Aviso: a API Key do Resend normalmente comeca com 're_'."
    read_or_exit RETRY_RS "   Redigitar API Key do Resend? [S/n]: "
    RETRY_RS="$(to_lower "$(trim "${RETRY_RS:-s}")")"
    if [[ "$RETRY_RS" == "n" || "$RETRY_RS" == "nao" ]]; then
      BACKUP_ENABLED="yes"
      BACKUP_SMTP_PASS="$BACKUP_API_KEY"
      break
    fi
  fi
done

RUN_VERIFY_AT_END="yes"
read_or_exit ASK_VERIFY "4) Executar verificacao completa (servicos, TLS, DNS e SMTP/IMAP) ao final? [S/n]: "
ASK_VERIFY="$(to_lower "$(trim "${ASK_VERIFY:-s}")")"
if [[ "$ASK_VERIFY" == "n" || "$ASK_VERIFY" == "nao" ]]; then
  RUN_VERIFY_AT_END="no"
fi

WARMUP_SEEDS_POOL_1=""
WARMUP_SEEDS_POOL_2=""
WARMUP_SEEDS_POOL_3=""
WARMUP_SEEDS_POOL_4=""
WARMUP_SEEDS_POOL_5=""
WARMUP_POOLS=("$WARMUP_SEEDS_POOL_1" "$WARMUP_SEEDS_POOL_2" "$WARMUP_SEEDS_POOL_3" "$WARMUP_SEEDS_POOL_4" "$WARMUP_SEEDS_POOL_5")

echo
echo "5) Contas de aquecimento (seed accounts) autorizadas para iniciar o warm-up:"
echo "   - Informe seus proprios e-mails seed separados por ; ou , (ou caminho de arquivo .txt/.csv)."
echo "   - Pressione [ENTER] para pular agora e adicionar depois em /opt/mail-warmup/<dominio>/seeds.json."
read_or_exit WARMUP_SEEDS_INPUT "   E-mails seed / arquivo [Enter = configurar depois]: "
WARMUP_SEEDS_INPUT="$(trim "${WARMUP_SEEDS_INPUT:-}")"
WARMUP_SEEDS_MS_POOL="${WARMUP_SEEDS_MS_POOL:-}"

DYN_KEYS_ARR=()
DYN_MODES_ARR=()
for d in "${DOMAINS[@]}"; do
  DYN_KEYS_ARR+=("${DYNADOT_KEYS[$d]:-}")
  DYN_MODES_ARR+=("${DYNADOT_ACCOUNT_NOTES[$d]:-}")
done
DOMAINS_PIPE="$(IFS='|'; printf '%s' "${DOMAINS[*]}")"
DYNADOT_KEYS_PIPE="$(IFS='|'; printf '%s' "${DYN_KEYS_ARR[*]}")"
DYNADOT_MODES_PIPE="$(IFS='|'; printf '%s' "${DYN_MODES_ARR[*]}")"

echo
echo "----------- CONFIGURACAO AUTOMATICA APLICADA -----------"
echo "IP da VPS       : ${SERVER_IP}"
echo "Qtd. Dominios   : ${ACTIVE_DOMAIN_COUNT}"
for d in "${DOMAINS[@]}"; do
  lbl="${DOMAIN_LABELS[$d]}"
  dkey="${DYNADOT_KEYS[$d]:-}"
  dnote="${DYNADOT_ACCOUNT_NOTES[$d]:-}"
  echo "  - ${lbl}    : ${d} | Dynadot: $(mask_key "$dkey") [${dnote}]"
done
echo "Hostname SMTP   : ${PRIMARY_MAIL_HOST}"
echo "Senha caixas    : ${DEFAULT_MAIL_PASS}"
echo "Senha painel    : ${PANEL_PASS}"
echo "E-mail Admin    : ${ADMIN_EMAIL}"
echo "Primario (S2GO) : ${PRIMARY_ENABLED} | API: $(mask_key "$PRIMARY_API_KEY") | SMTP User: ${PRIMARY_SMTP_USER:-nao informado}"
echo "Backup (Resend) : ${BACKUP_ENABLED} | $(mask_key "$BACKUP_API_KEY")"
echo "Roteamento      : Microsoft -> Relays | Demais -> VPS Direto"
echo "Painel Web VPS  : http://${SERVER_IP}:${PANEL_PORT} (user: ${PANEL_USER})"
if [[ -z "$WARMUP_SEEDS_INPUT" ]]; then
  echo "Seeds Warm-up   : pools unicos por dominio (sem contato@)"
else
  echo "Seeds Warm-up   : entrada customizada (sem contato@)"
fi
echo "Teste final     : ${RUN_VERIFY_AT_END}"
echo "--------------------------------------------------------"
echo "Iniciando instalacao automaticamente..."
echo

cat <<CONF > "$CONFIG_FILE"
SERVER_IP="${SERVER_IP}"
DOMAINS_LIST="${DOMAINS_PIPE}"
DYNADOT_KEYS_LIST="${DYNADOT_KEYS_PIPE}"
DYNADOT_MODES_LIST="${DYNADOT_MODES_PIPE}"
DOMAIN="${PRIMARY_DOMAIN}"
MAIL_HOST="${PRIMARY_MAIL_HOST}"
MAIL_USER="contato@${PRIMARY_DOMAIN}"
ADMIN_EMAIL="${ADMIN_EMAIL}"
DEFAULT_MAIL_PASS="${DEFAULT_MAIL_PASS}"
PRIMARY_ENABLED="${PRIMARY_ENABLED}"
PRIMARY_HOST="${PRIMARY_HOST}"
PRIMARY_PORT="${PRIMARY_PORT}"
PRIMARY_API_KEY="${PRIMARY_API_KEY}"
PRIMARY_SMTP_USER="${PRIMARY_SMTP_USER}"
PRIMARY_SMTP_PASS="${PRIMARY_SMTP_PASS}"
BACKUP_ENABLED="${BACKUP_ENABLED}"
BACKUP_HOST="${BACKUP_HOST}"
BACKUP_PORT="${BACKUP_PORT}"
BACKUP_API_KEY="${BACKUP_API_KEY}"
BACKUP_SMTP_USER="${BACKUP_SMTP_USER}"
BACKUP_SMTP_PASS="${BACKUP_SMTP_PASS}"
PANEL_PORT="${PANEL_PORT}"
PANEL_USER="${PANEL_USER}"
PANEL_PASS="${PANEL_PASS}"
WARMUP_SEEDS_INPUT="${WARMUP_SEEDS_INPUT}"
WARMUP_SEEDS_MS_POOL="${WARMUP_SEEDS_MS_POOL}"
RUN_VERIFY_AT_END="${RUN_VERIFY_AT_END}"
CONF
chmod 600 "$CONFIG_FILE"

echo "[1/8] Ajustando hostname e instalando pacotes..."
hostnamectl set-hostname "$PRIMARY_MAIL_HOST" || true
sed -i "/[[:space:]]mail(\\.:[[:alnum:].-]+)?([[:space:]]|\$)/d" /etc/hosts 2>/dev/null || true
HOST_ALIASES="mail"
for d in "${DOMAINS[@]}"; do
  HOST_ALIASES="${HOST_ALIASES} mail.${d}"
done
echo "${SERVER_IP} ${HOST_ALIASES}" >> /etc/hosts

apt-get update -y || true
apt-get install -y postfix postfix-pcre dovecot-core dovecot-imapd \
  opendkim opendkim-tools certbot ufw fail2ban dnsutils ca-certificates curl python3 \
  libsasl2-modules ssl-cert || true

echo "[2/8] Configurando firewall (UFW)..."
ufw allow 22/tcp || true
ufw allow 25/tcp || true
ufw allow 80/tcp || true
ufw allow 465/tcp || true
ufw allow 587/tcp || true
ufw allow 993/tcp || true
ufw allow "${PANEL_PORT}/tcp" || true
ufw --force enable || true

declare -A S2GO_FILES
declare -A RESEND_FILES
declare -A RESEND_IDS
declare -A DKIM_VALS

echo "[3/8] Registrando dominios e lendo registros DNS nas APIs SMTP2GO e Resend..."
for d in "${DOMAINS[@]}"; do
  lbl="${DOMAIN_LABELS[$d]}"
  s2go_f="${TMP_DIR}/s2go_${d}.tsv"
  resend_f="${TMP_DIR}/resend_${d}.tsv"
  : > "$s2go_f"
  : > "$resend_f"
  S2GO_FILES["$d"]="$s2go_f"
  RESEND_FILES["$d"]="$resend_f"
  RESEND_IDS["$d"]=""

  if [[ -n "$PRIMARY_API_KEY" ]]; then
    echo "   -> [${lbl} - ${d}] Registrando/consultando dominio na API do SMTP2GO..."
    S2GO_ADD="$(curl -sS -X POST "https://api.smtp2go.com/v3/domain/add" \
      -H "Content-Type: application/json" \
      -H "X-Smtp2go-Api-Key: ${PRIMARY_API_KEY}" \
      -d "{\"api_key\":\"${PRIMARY_API_KEY}\",\"domain\":\"${d}\",\"auto_verify\":true}" || true)"

    S2GO_VIEW="$(curl -sS -X POST "https://api.smtp2go.com/v3/domain/view" \
      -H "Content-Type: application/json" \
      -H "X-Smtp2go-Api-Key: ${PRIMARY_API_KEY}" \
      -d "{\"api_key\":\"${PRIMARY_API_KEY}\",\"domain\":\"${d}\"}" || true)"

    python3 - "$S2GO_ADD" "$S2GO_VIEW" "$d" > "$s2go_f" 2>/dev/null <<'PYEOF' || true
import json, sys

add_raw, view_raw, target = sys.argv[1], sys.argv[2], sys.argv[3].strip().lower()
records = []

def extract_from_entry(entry):
    if not isinstance(entry, dict):
        return
    d_obj = entry.get("domain", entry)
    if not isinstance(d_obj, dict):
        return
    full = str(d_obj.get("fulldomain") or d_obj.get("full_domain") or "").strip().lower()
    dom = str(d_obj.get("domain") or "").strip().lower()
    tld = str(d_obj.get("tld") or "").strip().lower()
    combined = f"{dom}.{tld}" if dom and tld else ""
    if full and full != target:
        return
    if not full and combined and combined != target:
        return
    if not full and not combined and dom and dom != target and not target.startswith(dom + "."):
        return

    rpath_sel = str(d_obj.get("rpath_selector") or d_obj.get("returnpath_subdomain") or "").strip()
    rpath_val = str(
        d_obj.get("rpath_expected")
        or d_obj.get("rpath_value")
        or d_obj.get("rpath_cname")
        or ("return.smtp2go.net" if rpath_sel else "")
    ).strip()
    if rpath_sel and rpath_val:
        records.append(("CNAME", rpath_sel, rpath_val, ""))

    dkim_sel = str(d_obj.get("dkim_selector") or "").strip()
    dkim_val = str(
        d_obj.get("dkim_expected")
        or d_obj.get("dkim_value")
        or d_obj.get("dkim_cname")
        or ("dkim.smtp2go.net" if dkim_sel else "")
    ).strip()
    if dkim_sel and dkim_val:
        if "._domainkey" not in dkim_sel:
            dkim_sel = f"{dkim_sel}._domainkey"
        records.append(("CNAME", dkim_sel, dkim_val, ""))

    trackers = entry.get("trackers") if isinstance(entry.get("trackers"), list) else d_obj.get("trackers")
    if isinstance(trackers, list):
        for trk in trackers:
            if not isinstance(trk, dict):
                continue
            trk_sub = str(trk.get("subdomain") or trk.get("tracking_subdomain") or trk.get("full_domain") or "").strip()
            trk_val = str(
                trk.get("cname_expected")
                or trk.get("tracking_expected")
                or trk.get("tracking_value")
                or ("track.smtp2go.net" if trk_sub else "")
            ).strip()
            if trk_sub and trk_val:
                records.append(("CNAME", trk_sub, trk_val, ""))
    else:
        trk_sub = str(d_obj.get("tracking_subdomain") or "").strip()
        trk_val = str(
            d_obj.get("tracking_expected")
            or d_obj.get("tracking_value")
            or ("track.smtp2go.net" if trk_sub else "")
        ).strip()
        if trk_sub and trk_val:
            records.append(("CNAME", trk_sub, trk_val, ""))

for raw in (view_raw, add_raw):
    try:
        data = json.loads(raw)
    except Exception:
        continue
    d = data.get("data", {})
    if isinstance(d, dict):
        if isinstance(d.get("domains"), list):
            for entry in d["domains"]:
                extract_from_entry(entry)
        elif "domain" in d:
            extract_from_entry(d)
    if records:
        break

seen = set()
for rtype, rhost, rval, rprio in records:
    key = (rtype, rhost.lower())
    if key not in seen:
        seen.add(key)
        print(f"{rtype}\t{rhost}\t{rval}\t{rprio}")
PYEOF

    if [[ -s "$s2go_f" ]]; then
      echo "      Registros DNS SMTP2GO (${lbl} - ${d}):"
      cat "$s2go_f"
    fi
  fi

  if [[ "$BACKUP_ENABLED" == "yes" && -n "$BACKUP_API_KEY" ]]; then
    echo "   -> [${lbl} - ${d}] Registrando/consultando dominio na API do Resend..."
    RESEND_CREATE="$(curl -sS -X POST "https://api.resend.com/domains" \
      -H "Authorization: Bearer ${BACKUP_API_KEY}" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"${d}\"}" || true)"

    RD_ID="$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    print(data.get("id", "") or "")
except Exception:
    pass
' "$RESEND_CREATE" 2>/dev/null || true)"

    if [[ -z "$RD_ID" ]]; then
      RESEND_LIST="$(curl -sS -X GET "https://api.resend.com/domains" \
        -H "Authorization: Bearer ${BACKUP_API_KEY}" || true)"
      RD_ID="$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    target = sys.argv[2].strip().lower()
    for item in data.get("data", []):
        if str(item.get("name", "")).strip().lower() == target:
            print(item.get("id", "") or "")
            break
except Exception:
    pass
' "$RESEND_LIST" "$d" 2>/dev/null || true)"
    fi

    if [[ -n "$RD_ID" ]]; then
      RESEND_IDS["$d"]="$RD_ID"
      RESEND_GET="$(curl -sS -X GET "https://api.resend.com/domains/${RD_ID}" \
        -H "Authorization: Bearer ${BACKUP_API_KEY}" || true)"
      python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    for rec in data.get("records", []):
        rtype = str(rec.get("type") or "").strip().upper()
        rname = str(rec.get("name") or "").strip()
        rval = str(rec.get("value") or "").strip()
        raw_prio = rec.get("priority")
        rprio = str(raw_prio).strip() if raw_prio is not None else ""
        if rtype == "MX" and not rprio:
            rprio = "10"
        if rtype and rval:
            print(f"{rtype}\t{rname}\t{rval}\t{rprio}")
except Exception:
    pass
' "$RESEND_GET" > "$resend_f" 2>/dev/null || true

      if [[ -s "$resend_f" ]]; then
        echo "      Registros DNS Resend (${lbl} - ${d}):"
        cat "$resend_f"
      fi
    fi
  fi
done

echo
echo "[4/8] Configurando OpenDKIM e extraindo chaves default._domainkey para cada dominio..."
mkdir -p /etc/opendkim /var/spool/postfix/opendkim
: > /etc/opendkim/KeyTable
: > /etc/opendkim/SigningTable

for d in "${DOMAINS[@]}"; do
  KEY_DIR="/etc/opendkim/keys/${d}"
  mkdir -p "$KEY_DIR"
  if [[ ! -f "${KEY_DIR}/default.private" ]]; then
    opendkim-genkey -b 2048 -d "$d" -D "$KEY_DIR" -s default -v || true
  fi
  [[ -f "${KEY_DIR}/default.private" ]] && chmod 600 "${KEY_DIR}/default.private" || true

  echo "default._domainkey.${d} ${d}:default:${KEY_DIR}/default.private" >> /etc/opendkim/KeyTable
  echo "*@${d} default._domainkey.${d}" >> /etc/opendkim/SigningTable

  dkim_txt=""
  if [[ -f "${KEY_DIR}/default.txt" ]]; then
    dkim_txt="$(python3 -c '
import re, sys
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    txt = f.read()
parts = re.findall(r"\"([^\"]*)\"", txt)
print("".join(parts).strip())
' "${KEY_DIR}/default.txt" 2>/dev/null || true)"
  fi
  DKIM_VALS["$d"]="$dkim_txt"
done

chown -R opendkim:opendkim /etc/opendkim || true
chmod 750 /etc/opendkim || true
chown -R opendkim:postfix /var/spool/postfix/opendkim || true
chmod 750 /var/spool/postfix/opendkim || true
usermod -aG opendkim postfix 2>/dev/null || true

cat <<DKIMCONF > /etc/opendkim.conf
Syslog                  yes
SyslogSuccess           yes
LogWhy                  yes
Canonicalization        relaxed/simple
Mode                    sv
SubDomains              no
AutoRestart             yes
AutoRestartRate         10/1h
Background              yes
DNSTimeout              5
SignatureAlgorithm      rsa-sha256
UMask                   002
UserID                  opendkim:opendkim
Socket                  local:/var/spool/postfix/opendkim/opendkim.sock
PidFile                 /run/opendkim/opendkim.pid
KeyTable                refile:/etc/opendkim/KeyTable
SigningTable            refile:/etc/opendkim/SigningTable
ExternalIgnoreList      refile:/etc/opendkim/TrustedHosts
InternalHosts           refile:/etc/opendkim/TrustedHosts
DKIMCONF

if [[ -f /etc/default/opendkim ]]; then
  if grep -qE '^#?SOCKET=' /etc/default/opendkim; then
    sed -i 's|^#\?SOCKET=.*|SOCKET="local:/var/spool/postfix/opendkim/opendkim.sock"|' /etc/default/opendkim
  else
    echo 'SOCKET="local:/var/spool/postfix/opendkim/opendkim.sock"' >> /etc/default/opendkim
  fi
fi
systemctl daemon-reload 2>/dev/null || true

{
  echo "127.0.0.1"
  echo "localhost"
  echo "${SERVER_IP}"
  for d in "${DOMAINS[@]}"; do
    echo "*.${d}"
  done
} > /etc/opendkim/TrustedHosts

echo
echo "[5/8] Sincronizando registros DNS (VPS/Postfix, SMTP2GO e Resend) por dominio na Dynadot..."
declare -A DYNADOT_DOMAIN_RESULTS
DYN_OK_COUNT=0
DYN_CONFIGURED_COUNT=0

export_manual_dns_file() {
  local target_dom="$1"
  local out_txt="/root/dns-pendente-${target_dom}.txt"
  local target_dkim="${DKIM_VALS[$target_dom]:-}"
  local target_s2go="${S2GO_FILES[$target_dom]:-}"
  local target_resend="${RESEND_FILES[$target_dom]:-}"
  local spf_str="v=spf1 mx ip4:${SERVER_IP}"
  [[ "$PRIMARY_ENABLED" == "yes" ]] && spf_str="${spf_str} include:spf.smtp2go.com"
  [[ "$BACKUP_ENABLED" == "yes" ]] && spf_str="${spf_str} include:spf.resend.com"
  spf_str="${spf_str} ~all"

  {
    printf '# Registros DNS para %s\n' "${target_dom}"
    printf 'A\tmail\t%s\n' "${SERVER_IP}"
    printf 'MX\t@\tmail.%s\t(Prioridade: 10)\n' "${target_dom}"
    printf 'TXT\t@\t%s\n' "${spf_str}"
    [[ -n "$target_dkim" ]] && printf 'TXT\tdefault._domainkey\t%s\n' "${target_dkim}"
    printf 'TXT\t_dmarc\tv=DMARC1; p=none; rua=mailto:contato@%s\n' "${target_dom}"
    [[ -s "$target_s2go" ]] && cat "$target_s2go"
    [[ -s "$target_resend" ]] && cat "$target_resend"
  } > "$out_txt"
  chmod 600 "$out_txt"
}

run_dynadot_sync_domain() {
  local target_dom="$1"
  local dom_dyn_key="$2"
  local dom_lbl="${DOMAIN_LABELS[$target_dom]}"
  local target_mail_host="mail.${target_dom}"
  local target_admin="contato@${target_dom}"
  local target_dkim="${DKIM_VALS[$target_dom]:-}"
  local target_s2go="${S2GO_FILES[$target_dom]:-}"
  local target_resend="${RESEND_FILES[$target_dom]:-}"
  local manual_f="${TMP_DIR}/manual_empty.tsv"
  : > "$manual_f"

  echo "   -> [${dom_lbl} - ${target_dom}] Sincronizando DNS na Dynadot ($(mask_key "$dom_dyn_key"))..."
  python3 - "$target_dom" "$target_mail_host" "mail" "$SERVER_IP" "$target_admin" \
    "$dom_dyn_key" "$target_dkim" "$target_s2go" "$target_resend" \
    "$manual_f" "$PRIMARY_ENABLED" "$BACKUP_ENABLED" <<'PYEOF'
import json, os, sys, urllib.parse, urllib.request

(
    domain, mail_host, mail_subhost, server_ip, admin_email,
    dyn_key, dkim_val, s2go_file, resend_file, manual_file,
    prim_en, back_en
) = sys.argv[1:]

domain = domain.strip().lower().rstrip(".")
mail_host = mail_host.strip().lower().rstrip(".")

def api_get(params_list):
    url = "https://api.dynadot.com/api3.json?" + urllib.parse.urlencode(params_list)
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8", errors="replace"))

def extract_resp_status(obj):
    if not isinstance(obj, dict):
        return "", "Resposta invalida"
    if "Response" in obj and isinstance(obj["Response"], dict):
        r = obj["Response"]
        return str(r.get("ResponseCode", "")), str(r.get("Error") or r.get("Status") or "")
    for k in ("GetDnsResponse", "SetDnsResponse", "SetClearDomainSettingResponse"):
        if k in obj and isinstance(obj[k], dict):
            r = obj[k]
            hdr = r.get("GetDnsHeader") or r.get("SetDnsHeader") or {}
            code = r.get("ResponseCode", hdr.get("ResponseCode", ""))
            err = r.get("Error") or hdr.get("Error") or r.get("Status") or hdr.get("Status") or ""
            return str(code), str(err)
    return str(obj.get("ResponseCode", "")), str(obj.get("Error") or obj.get("Status") or "")

try:
    cur = api_get([("key", dyn_key), ("command", "get_dns"), ("domain", domain)])
except Exception as e:
    print(f"      ERRO conexao get_dns Dynadot [{domain}]: {e}")
    sys.exit(1)

code, err = extract_resp_status(cur)
if code not in ("0", "200", ""):
    print(f"      ERRO get_dns Dynadot [{domain}]:", err or cur)
    sys.exit(1)

resp_obj = cur.get("GetDnsResponse", cur)
ns_settings = (
    resp_obj.get("GetDns", {}).get("NameServerSettings")
    or resp_obj.get("GetDnsContent", {}).get("NameServerSettings")
    or {}
)
ttl_val = str(ns_settings.get("TTL") or "300").strip()
if not ttl_val.isdigit():
    ttl_val = "300"

def as_list(val):
    if isinstance(val, list):
        return val
    if isinstance(val, dict):
        return [val]
    return []

raw_main = as_list(ns_settings.get("MainDomains"))
if not raw_main:
    dc = resp_obj.get("DnsContent", {})
    ml = dc.get("MainRecordList", [])
    if isinstance(ml, dict):
        ml = ml.get("MainRecord", [])
    raw_main = as_list(ml)

raw_sub = as_list(ns_settings.get("SubDomains"))
if not raw_sub:
    dc = resp_obj.get("DnsContent", {})
    sl = dc.get("SubdomainRecordList", [])
    if isinstance(sl, dict):
        sl = sl.get("SubdomainRecord", [])
    raw_sub = as_list(sl)

def norm_host(h):
    h = (h or "").strip().rstrip(".")
    hl = h.lower()
    if not hl or hl == "@" or hl == domain:
        return "@"
    suffix = "." + domain
    if hl.endswith(suffix):
        h = h[:-len(suffix)]
    return h.rstrip(".") or "@"

def clean_val(rtype, val):
    v = (val or "").strip()
    if rtype in ("cname", "mx") and v.endswith("."):
        v = v.rstrip(".")
    return v

main_records = []
for item in raw_main:
    if not isinstance(item, dict):
        continue
    rtype = str(item.get("RecordType") or item.get("Type") or "").strip().lower()
    rval = clean_val(rtype, str(item.get("Value") or ""))
    rprio = str(item.get("Value2") or item.get("Priority") or "").strip()
    if rtype and rval:
        main_records.append((rtype, rval, rprio))

subs = {}
for item in raw_sub:
    if not isinstance(item, dict):
        continue
    shost = norm_host(str(item.get("Subhost") or item.get("SubHost") or item.get("Subdomain") or ""))
    rtype = str(item.get("RecordType") or item.get("Type") or "").strip().lower()
    rval = clean_val(rtype, str(item.get("Value") or ""))
    rprio = str(item.get("Value2") or item.get("Priority") or "").strip()
    if shost == "@" and rtype and rval:
        main_records.append((rtype, rval, rprio))
    elif shost and rtype and rval:
        subs[(shost.lower(), rtype)] = (shost, rtype, rval, rprio)

replaced_root_mx = False
replaced_root_spf = False

def upsert_record(rtype, host, val, prio=""):
    global main_records, replaced_root_mx, replaced_root_spf
    rtype = (rtype or "").strip().lower()
    h = norm_host(host)
    val = clean_val(rtype, val)
    prio = (prio or "").strip()
    if not rtype or not val:
        return
    if rtype == "mx" and not prio:
        prio = "10"

    if h == "@":
        if rtype == "mx":
            if not replaced_root_mx:
                main_records = [m for m in main_records if m[0] != "mx"]
                replaced_root_mx = True
            entry = ("mx", val, prio)
            if not any(m[0] == "mx" and m[1].lower() == val.lower() and m[2] == prio for m in main_records):
                main_records.append(entry)
        elif rtype == "txt" and val.lower().startswith("v=spf1"):
            if not replaced_root_spf:
                main_records = [
                    m for m in main_records
                    if not (m[0] == "txt" and m[1].lower().startswith("v=spf1"))
                ]
                replaced_root_spf = True
            main_records.append(("txt", val, ""))
        elif rtype == "txt":
            if not any(m[0] == "txt" and m[1] == val for m in main_records):
                main_records.append(("txt", val, ""))
        elif rtype in ("a", "aaaa", "cname"):
            if rtype == "cname":
                main_records = [m for m in main_records if m[0] not in ("a", "aaaa", "cname")]
            else:
                main_records = [m for m in main_records if m[0] not in (rtype, "cname")]
            main_records.append((rtype, val, ""))
        else:
            main_records = [m for m in main_records if not (m[0] == rtype and m[1].lower() == val.lower())]
            main_records.append((rtype, val, prio))
    else:
        hl = h.lower()
        if rtype == "cname":
            for k in [k for k in subs if k[0] == hl]:
                del subs[k]
        else:
            subs.pop((hl, "cname"), None)
        subs[(hl, rtype)] = (h, rtype, val, prio if rtype == "mx" else "")

spf_parts = ["v=spf1", "mx", f"ip4:{server_ip}"]
if prim_en == "yes":
    spf_parts.append("include:spf.smtp2go.com")
if back_en == "yes":
    spf_parts.append("include:spf.resend.com")
spf_parts.append("~all")

extra_records = []
for path in (s2go_file, resend_file, manual_file):
    if path and os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as fh:
            for line in fh:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 3:
                    rtype = parts[0].strip().lower()
                    rhost = norm_host(parts[1].strip())
                    rval = parts[2].strip()
                    rprio = parts[3].strip() if len(parts) > 3 else ""
                    if rtype == "txt" and rhost == "@" and rval.lower().startswith("v=spf1"):
                        for tok in rval.split()[1:]:
                            tl = tok.lower()
                            if tl not in ("~all", "-all", "?all", "+all") and tok not in spf_parts:
                                spf_parts.insert(-1, tok)
                    elif rtype and rval:
                        extra_records.append((rtype, rhost, rval, rprio))

spf_val = " ".join(spf_parts)

upsert_record("a", mail_subhost or "mail", server_ip)
upsert_record("mx", "@", mail_host, "10")
upsert_record("txt", "@", spf_val)
if dkim_val:
    upsert_record("txt", "default._domainkey", dkim_val)
upsert_record("txt", "_dmarc", f"v=DMARC1; p=none; rua=mailto:{admin_email}")

for rtype, rhost, rval, rprio in extra_records:
    upsert_record(rtype, rhost, rval, rprio)

sub_list = list(subs.values())

def build_params(mains, sub_chunk, append_mode=False):
    p = [
        ("key", dyn_key),
        ("command", "set_dns2"),
        ("domain", domain),
        ("ttl", ttl_val),
    ]
    if append_mode:
        p.append(("add_dns_to_current_setting", "1"))
    for idx, (rtype, rval, rprio) in enumerate(mains[:20]):
        p.append((f"main_record_type{idx}", rtype))
        p.append((f"main_record{idx}", rval))
        if rtype == "mx" and rprio:
            p.append((f"main_recordx{idx}", rprio))
    for idx, (shost, rtype, rval, rprio) in enumerate(sub_chunk[:100]):
        p.append((f"subdomain{idx}", shost))
        p.append((f"sub_record_type{idx}", rtype))
        p.append((f"sub_record{idx}", rval))
        if rtype == "mx" and rprio:
            p.append((f"sub_recordx{idx}", rprio))
    return p

def encoded_len(params_list):
    return len("https://api.dynadot.com/api3.json?" + urllib.parse.urlencode(params_list))

batches = []
first_chunk = []
rem_idx = 0
while rem_idx < len(sub_list):
    candidate = first_chunk + [sub_list[rem_idx]]
    if encoded_len(build_params(main_records, candidate, append_mode=False)) <= 1800 or not first_chunk:
        first_chunk = candidate
        rem_idx += 1
    else:
        break
batches.append(build_params(main_records, first_chunk, append_mode=False))

while rem_idx < len(sub_list):
    chunk = []
    while rem_idx < len(sub_list):
        candidate = chunk + [sub_list[rem_idx]]
        if encoded_len(build_params([], candidate, append_mode=True)) <= 1800 or not chunk:
            chunk = candidate
            rem_idx += 1
        else:
            break
    batches.append(build_params([], chunk, append_mode=True))

def send_all_batches():
    results = []
    for params_list in batches:
        res = api_get(params_list)
        results.append(res)
        rcode, rerr = extract_resp_status(res)
        if rcode not in ("0", "200", ""):
            return False, rerr or json.dumps(res, ensure_ascii=False), results
    return True, "", results

ok, err_msg, res_list = send_all_batches()

if not ok and "email settings" in err_msg.lower():
    try:
        api_get([
            ("key", dyn_key),
            ("command", "set_clear_domain_setting"),
            ("domain", domain),
            ("service", "email_forwarding"),
        ])
    except Exception:
        pass
    ok, err_msg, res_list = send_all_batches()
    if not ok and "email settings" in err_msg.lower():
        print(f"      AVISO [{domain}]: Ainda ha 'Email Settings' ativo no painel da Dynadot.")
        sys.exit(2)

if ok:
    print(f"      SUCESSO Dynadot set_dns2 [{domain}] ({len(batches)} lote(s))")
    sys.exit(0)
else:
    print(f"      ERRO set_dns2 Dynadot [{domain}]:", err_msg)
    sys.exit(1)
PYEOF
}

for d in "${DOMAINS[@]}"; do
  dom_dyn_key="${DYNADOT_KEYS[$d]:-}"
  if [[ -n "$dom_dyn_key" ]]; then
    DYN_CONFIGURED_COUNT=$((DYN_CONFIGURED_COUNT + 1))
    set +e
    run_dynadot_sync_domain "$d" "$dom_dyn_key"
    DYN_RC=$?
    set -e
    if [[ "$DYN_RC" -eq 0 ]]; then
      DYN_OK_COUNT=$((DYN_OK_COUNT + 1))
      DYNADOT_DOMAIN_RESULTS["$d"]="OK via API"
    elif [[ "$DYN_RC" -eq 2 ]]; then
      export_manual_dns_file "$d"
      DYNADOT_DOMAIN_RESULTS["$d"]="Falha (Email Settings ativo -> salvo em /root/dns-pendente-${d}.txt)"
    else
      export_manual_dns_file "$d"
      DYNADOT_DOMAIN_RESULTS["$d"]="Falha API (salvo em /root/dns-pendente-${d}.txt)"
    fi
  else
    export_manual_dns_file "$d"
    DYNADOT_DOMAIN_RESULTS["$d"]="Manual/Outro provedor (salvo em /root/dns-pendente-${d}.txt)"
  fi
done

if [[ "$DYN_CONFIGURED_COUNT" -eq 0 ]]; then
  DYNADOT_STATUS="Nao configurado (arquivos /root/dns-pendente-*.txt gerados)"
else
  DYNADOT_STATUS="Sincronizado (${DYN_OK_COUNT}/${DYN_CONFIGURED_COUNT} com API; total ${#DOMAINS[@]} dominio(s))"
fi

echo
echo "[6/8] Configurando Dovecot, Postfix (roteamento duplo) e TLS para ${ACTIVE_DOMAIN_COUNT} dominio(s)..."
systemctl stop postfix dovecot 2>/dev/null || true

CERT_NAMES_ARGS=()
RESOLVED_MAIL_HOSTS=()
for d in "${DOMAINS[@]}"; do
  mh="mail.${d}"
  for attempt in 1 2 3; do
    IP_1111="$(dig -4 +short A "$mh" @1.1.1.1 +time=2 +tries=1 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | tail -n1 || true)"
    if [[ "$IP_1111" == "$SERVER_IP" ]]; then
      RESOLVED_MAIL_HOSTS+=("$mh")
      break
    fi
    [[ "$attempt" -lt 3 ]] && sleep 3
  done
done

if [[ "${#RESOLVED_MAIL_HOSTS[@]}" -gt 0 ]]; then
  cdir="/etc/letsencrypt/live/${PRIMARY_MAIL_HOST}"
  need_cert=0
  if [[ ! -f "${cdir}/fullchain.pem" || ! -f "${cdir}/privkey.pem" ]]; then
    need_cert=1
  elif ! openssl x509 -in "${cdir}/fullchain.pem" -noout -checkend 86400 >/dev/null 2>&1; then
    need_cert=1
  else
    cert_txt="$(openssl x509 -in "${cdir}/fullchain.pem" -noout -text 2>/dev/null || true)"
    for mh_chk in "${RESOLVED_MAIL_HOSTS[@]}"; do
      if ! echo "$cert_txt" | grep -qi "DNS:${mh_chk}"; then
        need_cert=1
        break
      fi
    done
  fi
  if [[ "$need_cert" -eq 1 ]]; then
    CERT_D_ARGS=()
    for mh_chk in "${RESOLVED_MAIL_HOSTS[@]}"; do
      CERT_D_ARGS+=(-d "$mh_chk")
    done
    certbot certonly --standalone --non-interactive --agree-tos --cert-name "$PRIMARY_MAIL_HOST" --expand -m "$ADMIN_EMAIL" "${CERT_D_ARGS[@]}" || true
    if [[ ! -f "${cdir}/fullchain.pem" ]]; then
      certbot certonly --standalone --non-interactive --agree-tos -m "$ADMIN_EMAIL" -d "$PRIMARY_MAIL_HOST" || true
    fi
  fi
  for mh_chk in "${RESOLVED_MAIL_HOSTS[@]}"; do
    if [[ -f "${cdir}/fullchain.pem" ]] && openssl x509 -in "${cdir}/fullchain.pem" -noout -text 2>/dev/null | grep -qi "DNS:${mh_chk}"; then
      CERT_NAMES_ARGS+=("$mh_chk")
    fi
  done
fi

if [[ -f "/etc/letsencrypt/live/${PRIMARY_MAIL_HOST}/fullchain.pem" && -f "/etc/letsencrypt/live/${PRIMARY_MAIL_HOST}/privkey.pem" ]]; then
  CERT_FILE="/etc/letsencrypt/live/${PRIMARY_MAIL_HOST}/fullchain.pem"
  KEY_FILE="/etc/letsencrypt/live/${PRIMARY_MAIL_HOST}/privkey.pem"
  SSL_STATUS="Ativo (${#CERT_NAMES_ARGS[@]}/${#DOMAINS[@]} cert(s) Let's Encrypt valido(s))"
else
  CERT_FILE="/etc/ssl/certs/ssl-cert-snakeoil.pem"
  KEY_FILE="/etc/ssl/private/ssl-cert-snakeoil.key"
  SSL_STATUS="Pendente (certificado provisorio em uso; rode certbot apos propagacao DNS)"
fi

groupadd -g 5000 vmail 2>/dev/null || true
useradd -g vmail -u 5000 vmail -d /var/mail/vhosts -m -s /usr/sbin/nologin 2>/dev/null || true

: > /etc/dovecot/users
: > /etc/postfix/virtual_domains
: > /etc/postfix/vmailbox

PASS_HASH="$(doveadm pw -s SHA512-CRYPT -p "$DEFAULT_MAIL_PASS")"
for d in "${DOMAINS[@]}"; do
  m_user="contato@${d}"
  mkdir -p "/var/mail/vhosts/${d}/contato"/{cur,new,tmp}
  echo "${m_user}:${PASS_HASH}" >> /etc/dovecot/users
  echo "${d} OK" >> /etc/postfix/virtual_domains
  echo "${m_user} ${d}/contato/" >> /etc/postfix/vmailbox
done

chown -R vmail:vmail /var/mail/vhosts
chmod 755 /var/mail/vhosts
chmod -R u=rwX,g=rX,o= /var/mail/vhosts
chown root:dovecot /etc/dovecot/users
chmod 640 /etc/dovecot/users

if [[ -f /etc/dovecot/conf.d/10-auth.conf ]]; then
  sed -i 's/^!include auth-system.conf.ext/#!include auth-system.conf.ext/' /etc/dovecot/conf.d/10-auth.conf
fi

DOVECOT_VER="$(dovecot --version 2>/dev/null | awk '{print $1}' || echo "2.3")"
DOVECOT_MINOR="$(printf '%s' "$DOVECOT_VER" | awk -F. '{printf "%d%02d", $1, $2}')"

if [[ -f /etc/dovecot/dovecot.conf ]] && ! grep -qE '^[[:space:]]*!include[[:space:]]+conf\.d/\*\.conf' /etc/dovecot/dovecot.conf; then
  printf '\n!include conf.d/*.conf\n' >> /etc/dovecot/dovecot.conf
fi

if [[ "${DOVECOT_MINOR:-203}" -ge 204 ]]; then
  for df in /etc/dovecot/conf.d/10-ssl.conf /etc/dovecot/conf.d/10-mail.conf; do
    if [[ -f "$df" ]]; then
      sed -i -E 's/^[[:space:]]*(ssl_cert|ssl_key|mail_location)[[:space:]]*=/#\1 =/' "$df"
    fi
  done
  cat <<DOVECOT24 > /etc/dovecot/conf.d/99-mailserver.conf
protocols = imap
mail_driver = maildir
mail_path = /var/mail/vhosts/%{user | domain}/%{user | username}
mail_home = /var/mail/vhosts/%{user | domain}/%{user | username}
mail_inbox_path =
mail_privileged_group = vmail
mail_uid = 5000
mail_gid = 5000
first_valid_uid = 5000
last_valid_uid = 5000

ssl = required
ssl_server_cert_file = ${CERT_FILE}
ssl_server_key_file = ${KEY_FILE}

auth_mechanisms = plain login

passdb passwd-file {
  passwd_file_path = /etc/dovecot/users
  default_password_scheme = SHA512-CRYPT
}

userdb static {
  fields {
    uid = vmail
    gid = vmail
    home = /var/mail/vhosts/%{user | domain}/%{user | username}
  }
}

service imap-login {
  inet_listener imaps {
    port = 993
    ssl = yes
  }
}

service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0660
    user = postfix
    group = postfix
  }
}
DOVECOT24
else
  cat <<DOVECOT23 > /etc/dovecot/conf.d/99-mailserver.conf
protocols = imap
mail_location = maildir:/var/mail/vhosts/%d/%n
mail_privileged_group = vmail

ssl = required
ssl_cert = <${CERT_FILE}
ssl_key = <${KEY_FILE}

auth_mechanisms = plain login

passdb {
  driver = passwd-file
  args = scheme=SHA512-CRYPT username_format=%u /etc/dovecot/users
}

userdb {
  driver = static
  args = uid=vmail gid=vmail home=/var/mail/vhosts/%d/%n
}

service imap-login {
  inet_listener imaps {
    port = 993
    ssl = yes
  }
}

service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0660
    user = postfix
    group = postfix
  }
}
DOVECOT23
fi

MYDEST_SEEN=" localhost "
MYDEST_LIST=("localhost")
ALLOWED_SENDERS=()

add_hosted_domain_to_maps() {
  local dom="$1"
  [[ -z "$dom" ]] && return 0
  if [[ "$MYDEST_SEEN" != *" ${dom} "* ]]; then
    MYDEST_SEEN+="${dom} "
    MYDEST_LIST+=("$dom")
    ALLOWED_SENDERS+=("$dom")
  fi
  if [[ "$MYDEST_SEEN" != *" mail.${dom} "* ]]; then
    MYDEST_SEEN+="mail.${dom} "
    MYDEST_LIST+=("mail.${dom}")
    ALLOWED_SENDERS+=("mail.${dom}")
  fi
}

for d in "${DOMAINS[@]}"; do
  add_hosted_domain_to_maps "$d"
done
# Dominios adicionais opcionais via variavel de ambiente EXTRA_LOCAL_DOMAINS (ex: "d1.com d2.com")
for extra_d in ${EXTRA_LOCAL_DOMAINS:-}; do
  add_hosted_domain_to_maps "$extra_d"
done

MYDEST_STR="$(printf '%s\n' "${MYDEST_LIST[@]}" | paste -sd, - | sed 's/,/, /g')"

: > /etc/postfix/allowed_sender_domains
: > /etc/postfix/allowed_sender_domains_ok
for sdom in "${ALLOWED_SENDERS[@]}"; do
  echo "${sdom} permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination" >> /etc/postfix/allowed_sender_domains
  echo "${sdom} OK" >> /etc/postfix/allowed_sender_domains_ok
done

postmap /etc/postfix/virtual_domains
postmap /etc/postfix/vmailbox
postmap /etc/postfix/allowed_sender_domains
postmap /etc/postfix/allowed_sender_domains_ok

touch /etc/aliases
for al in "postmaster: root" "abuse: root" "contato: root" "noreply: root" "webmaster: root"; do
  al_key="${al%%:*}"
  if ! grep -qE "^[[:space:]]*${al_key}:" /etc/aliases; then
    echo "$al" >> /etc/aliases
  fi
done
newaliases || true

postconf -e "myhostname = ${PRIMARY_MAIL_HOST}"
postconf -e "mydomain = ${PRIMARY_DOMAIN}"
postconf -e "myorigin = \$mydomain"
postconf -e "mydestination = ${MYDEST_STR}"
postconf -e "mynetworks = 127.0.0.0/8"
postconf -e "inet_interfaces = all"
postconf -e "inet_protocols = ipv4"
postconf -e "alias_maps = hash:/etc/aliases"
postconf -e "alias_database = hash:/etc/aliases"
postconf -e "local_recipient_maps ="
postconf -e "luser_relay = root"

# Avoid Postfix warning: do not list domain in BOTH mydestination and virtual_mailbox_domains
postconf -# virtual_mailbox_domains || true
postconf -# virtual_mailbox_maps || true

postconf -e "smtpd_tls_cert_file = ${CERT_FILE}"
postconf -e "smtpd_tls_key_file = ${KEY_FILE}"
postconf -e "smtpd_tls_security_level = may"
postconf -e "smtp_tls_security_level = may"
postconf -e "smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt"
postconf -e "smtpd_sasl_auth_enable = yes"
postconf -e "smtpd_sasl_type = dovecot"
postconf -e "smtpd_sasl_path = private/auth"
postconf -e "smtpd_relay_restrictions = check_sender_access hash:/etc/postfix/allowed_sender_domains, reject_unauth_destination"
postconf -e "smtpd_recipient_restrictions = check_sender_access hash:/etc/postfix/allowed_sender_domains, reject_unauth_destination"
postconf -e "milter_protocol = 6"
postconf -e "milter_default_action = accept"
postconf -e "milter_macro_daemon_name = ORIGINATING"
postconf -e "smtpd_milters = unix:opendkim/opendkim.sock"
postconf -e "non_smtpd_milters = \$smtpd_milters"

postconf -M submission/inet="submission inet n - y - - smtpd"
postconf -P "submission/inet/syslog_name=postfix/submission"
postconf -P "submission/inet/smtpd_tls_security_level=encrypt"
postconf -P "submission/inet/smtpd_sasl_auth_enable=yes"
postconf -P "submission/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject"
postconf -P "submission/inet/smtpd_sender_restrictions=check_sender_access hash:/etc/postfix/allowed_sender_domains_ok,reject"

postconf -M smtps/inet="smtps inet n - y - - smtpd"
postconf -P "smtps/inet/syslog_name=postfix/smtps"
postconf -P "smtps/inet/smtpd_tls_wrappermode=yes"
postconf -P "smtps/inet/smtpd_sasl_auth_enable=yes"
postconf -P "smtps/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject"
postconf -P "smtps/inet/smtpd_sender_restrictions=check_sender_access hash:/etc/postfix/allowed_sender_domains_ok,reject"

postconf -M resend-warmup/unix="resend-warmup unix - - n - - smtp"
postconf -P "resend-warmup/unix/syslog_name=postfix/resend-warmup"
postconf -P "resend-warmup/unix/relayhost=[${BACKUP_HOST}]:${BACKUP_PORT}"
postconf -P "resend-warmup/unix/smtp_sasl_auth_enable=yes"
postconf -P "resend-warmup/unix/smtp_sasl_password_maps=hash:/etc/postfix/sasl_passwd"
postconf -P "resend-warmup/unix/smtp_sasl_security_options=noanonymous"

postconf -# relayhost
postconf -# smtp_fallback_relay
postconf -# transport_maps
postconf -# sender_dependent_relayhost_maps
: > /etc/postfix/sasl_passwd
: > /etc/postfix/transport

if [[ "$PRIMARY_ENABLED" == "yes" ]]; then
  echo "[${PRIMARY_HOST}]:${PRIMARY_PORT} ${PRIMARY_SMTP_USER}:${PRIMARY_SMTP_PASS}" >> /etc/postfix/sasl_passwd
fi
if [[ "$BACKUP_ENABLED" == "yes" ]]; then
  echo "[${BACKUP_HOST}]:${BACKUP_PORT} ${BACKUP_SMTP_USER}:${BACKUP_SMTP_PASS}" >> /etc/postfix/sasl_passwd
fi

if [[ "$PRIMARY_ENABLED" == "yes" || "$BACKUP_ENABLED" == "yes" ]]; then
  postmap /etc/postfix/sasl_passwd
  chmod 600 /etc/postfix/sasl_passwd /etc/postfix/sasl_passwd.db
  postconf -e "smtp_sasl_auth_enable = yes"
  postconf -e "smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd"
  postconf -e "smtp_sasl_security_options = noanonymous"
else
  postconf -e "smtp_sasl_auth_enable = no"
fi

MS_NEXThop=""
if [[ "$PRIMARY_ENABLED" == "yes" && -n "$PRIMARY_SMTP_USER" && -n "$PRIMARY_SMTP_PASS" ]]; then
  MS_NEXThop="smtp:[${PRIMARY_HOST}]:${PRIMARY_PORT}"
  [[ "$BACKUP_ENABLED" == "yes" && -n "$BACKUP_SMTP_PASS" ]] && postconf -e "smtp_fallback_relay = [${BACKUP_HOST}]:${BACKUP_PORT}"
elif [[ "$BACKUP_ENABLED" == "yes" && -n "$BACKUP_SMTP_PASS" ]]; then
  MS_NEXThop="smtp:[${BACKUP_HOST}]:${BACKUP_PORT}"
fi

if [[ -n "$MS_NEXThop" ]]; then
  for hdom in "${MYDEST_LIST[@]}"; do
    echo "${hdom} local:" >> /etc/postfix/transport
  done
  for ms_dom in hotmail.com outlook.com live.com msn.com hotmail.com.br outlook.com.br; do
    echo "${ms_dom} ${MS_NEXThop}" >> /etc/postfix/transport
  done
  postmap /etc/postfix/transport
  postconf -e "transport_maps = hash:/etc/postfix/transport"
  postconf -e "default_transport = smtp:"
else
  postmap /etc/postfix/transport
  postconf -e "default_transport = smtp:"
fi

mkdir -p /etc/fail2ban/jail.d
if [[ -f /var/log/mail.log ]]; then
  cat <<'F2B' > /etc/fail2ban/jail.d/mailserver.conf
[postfix]
enabled = true

[dovecot]
enabled = true
F2B
else
  cat <<'F2B' > /etc/fail2ban/jail.d/mailserver.conf
[postfix]
enabled = true
backend = systemd

[dovecot]
enabled = true
backend = systemd
F2B
fi

mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat <<'HOOK' > /etc/letsencrypt/renewal-hooks/deploy/reload-mail.sh
#!/usr/bin/env bash
systemctl restart dovecot postfix
HOOK
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-mail.sh

echo

echo
echo "[7/8] Configurando motores de aquecimento 24h (VPS Direto + Relays Microsoft) e Painel Web..."
mkdir -p /opt/mail-warmup /opt/mail-warmup-resend /opt/mail-dashboard

cat <<'WARMPY' > /opt/mail-warmup/warmup-worker.py
#!/usr/bin/env python3
import argparse
import datetime
import email
from email.message import EmailMessage
import imaplib
import json
import logging
import os
import random
import smtplib
import ssl
import time

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [mail-warmup] %(levelname)s: %(message)s",
)

MICROSOFT_DOMAINS = {
    "hotmail.com", "outlook.com", "live.com", "msn.com",
    "hotmail.com.br", "outlook.com.br",
}

SUBJECTS = [
    "Confirmacao de contato e disponibilidade",
    "Retorno sobre solicitacao comercial",
    "Atualizacao rapida de atendimento",
    "Acompanhamento de proposta",
    "Informacoes solicitadas sobre servicos",
    "Validacao de recebimento",
    "Agendamento e proximo passo",
    "Resumo do atendimento de hoje",
]

OPENERS = [
    "Ola, tudo bem?",
    "Bom dia, espero que esteja bem.",
    "Ola, passando para confirmar nosso contato.",
    "Oi, tudo certo por ai?",
]

BODIES = [
    "Estou enviando esta mensagem apenas para confirmar que nosso canal de atendimento esta ativo e recebendo normalmente.",
    "Conforme conversamos, deixei o registro atualizado aqui para facilitar os proximos encaminhamentos desta semana.",
    "Caso precise ajustar algum detalhe ou horario, basta responder este e-mail que seguimos por aqui.",
    "Agradeco o retorno anterior e sigo a disposicao para dar continuidade assim que for conveniente.",
]

CLOSINGS = [
    "Atenciosamente,",
    "Abracos,",
    "Obrigado pelo retorno,",
    "Fico no aguardo,",
]

REPLIES = [
    "Recebido por aqui, tudo certo. Obrigado pelo envio!",
    "Confirmado, chegou normalmente na caixa de entrada.",
    "Perfeito, mensagem recebida. Seguimos falando.",
    "Obrigado pelo contato, tudo funcionando normalmente.",
]


def load_json(path, default):
    if not os.path.isfile(path):
        return default
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception as exc:
        logging.error("Falha ao ler %s: %s", path, exc)
        return default


def save_json(path, data):
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
    os.replace(tmp, path)


def is_excluded_seed(addr):
    em = (addr or "").strip().lower()
    if not em or "@" not in em:
        return True
    if em.startswith("contato@"):
        return True
    return False


def matches_target_filter(seed_email, mode_filter):
    dom = seed_email.split("@")[-1].strip().lower() if "@" in seed_email else ""
    is_ms = dom in MICROSOFT_DOMAINS
    if mode_filter == "microsoft_only":
        return is_ms
    if mode_filter == "non_microsoft":
        return not is_ms
    return True


def get_daily_target(cfg, day_number):
    schedule = cfg.get("ramp_schedule") or {}
    if str(day_number) in schedule:
        return max(1, int(schedule[str(day_number)]))
    if day_number in schedule:
        return max(1, int(schedule[day_number]))
    return max(1, int(cfg.get("max_daily_after_day10", 1000)))


def record_and_remove_bad_seed(seeds_path, bad_email):
    bad = (bad_email or "").strip().lower()
    if not bad or "@" not in bad:
        return
    try:
        existing = set()
        if os.path.isfile("/root/bounces.txt"):
            with open("/root/bounces.txt", "r", encoding="utf-8", errors="replace") as bf:
                for ln in bf:
                    if "@" in ln:
                        existing.add(ln.strip().lower())
        existing.add(bad)
        with open("/root/bounces.txt", "w", encoding="utf-8") as bf:
            for item in sorted(existing):
                bf.write(item + "\n")
    except Exception:
        pass

    seeds = load_json(seeds_path, [])
    if isinstance(seeds, list):
        filtered = [
            s for s in seeds
            if not (isinstance(s, dict) and str(s.get("email", "")).strip().lower() == bad)
        ]
        if len(filtered) != len(seeds):
            save_json(seeds_path, filtered)
            logging.warning("Seed bounce removido de %s: %s", seeds_path, bad)


def _smtp_send(host, port, user, password, msg, ctx):
    if port == 465:
        with smtplib.SMTP_SSL(host, port, timeout=25, context=ctx) as srv:
            if user and password:
                srv.login(user, password)
            srv.send_message(msg)
    else:
        with smtplib.SMTP(host, port, timeout=25) as srv:
            srv.ehlo()
            srv.starttls(context=ctx)
            srv.ehlo()
            if user and password:
                srv.login(user, password)
            srv.send_message(msg)


def send_warmup_email(cfg, recipient, subject, body_text, reply_to_msg_id=None):
    host = str(cfg.get("smtp_host") or "localhost").strip()
    port = int(cfg.get("smtp_port") or 587)
    user = str(cfg.get("smtp_auth_user") or "").strip()
    password = str(cfg.get("smtp_auth_password") or "").strip()
    sender = str(cfg.get("sender_email") or user).strip()
    sender_name = str(cfg.get("sender_name") or "").strip()

    sender_dom = sender.split("@")[-1].strip().lower() if "@" in sender else ""
    external_free_doms = {"gmail.com", "googlemail.com", "hotmail.com", "outlook.com", "live.com", "msn.com", "yahoo.com", "yahoo.com.br", "icloud.com"}
    if sender_dom in external_free_doms and (host == "localhost" or host.startswith("mail.") or "smtp2go" in host or "resend" in host):
        raise ValueError(f"Bloqueado envio pelo IP da VPS com remetente externo: {sender}")

    msg = EmailMessage()
    msg["From"] = f"{sender_name} <{sender}>" if sender_name else sender
    msg["To"] = recipient
    msg["Subject"] = subject
    msg["Date"] = email.utils.formatdate(localtime=True)
    msg["Message-ID"] = email.utils.make_msgid(domain=sender_dom or "localhost")
    if reply_to_msg_id:
        msg["In-Reply-To"] = reply_to_msg_id
        msg["References"] = reply_to_msg_id
    msg.set_content(body_text)

    ctx = ssl.create_default_context()
    try:
        _smtp_send(host, port, user, password, msg, ctx)
    except ssl.SSLCertVerificationError:
        is_local = (host == "localhost" or host.startswith("mail.")) and port in (587, 465)
        if cfg.get("allow_self_signed_local", True) and is_local:
            unverified = ssl._create_unverified_context()
            _smtp_send(host, port, user, password, msg, unverified)
        else:
            raise


def process_seed_imap(cfg, seed):
    imap_host = str(seed.get("imap_host") or "").strip()
    imap_pass = str(seed.get("imap_pass") or "").strip()
    seed_email = str(seed.get("email") or "").strip().lower()
    sender_email = str(cfg.get("sender_email") or "").strip().lower()

    if not imap_host or not imap_pass or not seed_email or not sender_email:
        return

    try:
        ctx = ssl.create_default_context()
        mail = imaplib.IMAP4_SSL(imap_host, int(seed.get("imap_port") or 993), ssl_context=ctx)
        mail.login(seed_email, imap_pass)

        for spam_box in ("Spam", "Junk", "[Gmail]/Spam", "INBOX.Spam", "INBOX.Junk"):
            typ, _ = mail.select(f'"{spam_box}"')
            if typ != "OK":
                continue
            typ, data = mail.search(None, f'(FROM "{sender_email}")')
            if typ == "OK" and data and data[0]:
                for num in data[0].split():
                    mail.copy(num, "INBOX")
                    mail.store(num, "+FLAGS", "\\Deleted")
                    logging.info("Resgatado de %s para INBOX em %s", spam_box, seed_email)
                mail.expunge()

        typ, _ = mail.select("INBOX")
        if typ == "OK":
            typ, data = mail.search(None, f'(UNSEEN FROM "{sender_email}")')
            if typ == "OK" and data and data[0]:
                for num in data[0].split()[:5]:
                    mail.store(num, "+FLAGS", "\\Seen")
                    # Respostas das contas seed externas devem sair apenas pelo SMTP do proprio provedor (nunca via IP da VPS)
                    if seed_email.endswith("@gmail.com") and random.random() <= float(cfg.get("reply_probability", 0.45)):
                        _, msg_data = mail.fetch(num, "(RFC822)")
                        if msg_data and msg_data[0]:
                            parsed = email.message_from_bytes(msg_data[0][1])
                            orig_subj = str(parsed.get("Subject", "Contato"))
                            orig_id = parsed.get("Message-ID")
                            re_subj = orig_subj if orig_subj.lower().startswith("re:") else f"Re: {orig_subj}"
                            reply_text = f"{random.choice(REPLIES)}\n\n-- {seed_email}"
                            rmsg = EmailMessage()
                            rmsg["From"] = seed_email
                            rmsg["To"] = sender_email
                            rmsg["Subject"] = re_subj
                            rmsg["Date"] = email.utils.formatdate(localtime=True)
                            rmsg["Message-ID"] = email.utils.make_msgid(domain="gmail.com")
                            if orig_id:
                                rmsg["In-Reply-To"] = orig_id
                                rmsg["References"] = orig_id
                            rmsg.set_content(reply_text)
                            _smtp_send("smtp.gmail.com", 587, seed_email, imap_pass, rmsg, ssl.create_default_context())
                            logging.info("Engajamento IMAP+resposta enviado via smtp.gmail.com de %s", seed_email)

        mail.logout()
    except Exception as exc:
        logging.warning("IMAP seed %s ignorado/erro: %s", seed_email, exc)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--work-dir", required=True)
    parser.add_argument("--label", default="warmup")
    args = parser.parse_args()

    cfg_path = os.path.join(args.work_dir, "config.json")
    seeds_path = os.path.join(args.work_dir, "seeds.json")
    state_path = os.path.join(args.work_dir, "state.json")

    logging.info("Iniciando worker [%s] em %s...", args.label, args.work_dir)
    while True:
        cfg = load_json(cfg_path, {})
        raw_seeds = load_json(seeds_path, [])
        mode_filter = str(cfg.get("target_filter", "all"))
        active_seeds = []
        for s in (raw_seeds if isinstance(raw_seeds, list) else []):
            if isinstance(s, str):
                em = s.strip().lower()
                item = {"email": em, "imap_host": "", "imap_port": 993, "imap_pass": "", "enabled": True}
            elif isinstance(s, dict):
                em = str(s.get("email", "")).strip().lower()
                item = s
            else:
                continue
            if item.get("enabled") is not False and not is_excluded_seed(em) and matches_target_filter(em, mode_filter):
                active_seeds.append(item)

        if not cfg or not active_seeds or cfg.get("enabled") is False:
            logging.info(
                "[%s] Sem config/seed compativel (filtro=%s) ou desabilitado. Aguardando 120s...",
                args.label, mode_filter
            )
            time.sleep(120)
            continue

        now = datetime.datetime.now()
        today_str = now.strftime("%Y-%m-%d")

        state = load_json(state_path, {
            "start_date": today_str,
            "current_date": today_str,
            "sent_today": 0,
            "consecutive_errors": 0,
            "seed_index": 0,
        })

        if state.get("current_date") != today_str:
            state["current_date"] = today_str
            state["sent_today"] = 0
            state["consecutive_errors"] = 0

        start_dt = datetime.datetime.strptime(state.get("start_date", today_str), "%Y-%m-%d").date()
        day_num = max(1, (now.date() - start_dt).days + 1)
        daily_target = get_daily_target(cfg, day_num)

        h_start = int(cfg.get("active_hour_start", 0))
        h_end = int(cfg.get("active_hour_end", 24))
        if not (h_start <= now.hour < h_end):
            time.sleep(300)
            continue

        if state["consecutive_errors"] >= int(cfg.get("max_consecutive_errors", 5)):
            logging.error("[%s] Pausado por excesso de erros consecutivos hoje (%s).", args.label, state["consecutive_errors"])
            time.sleep(900)
            continue

        if state["sent_today"] >= daily_target:
            time.sleep(300)
            continue

        idx = state.get("seed_index", 0) % len(active_seeds)
        seed = active_seeds[idx]
        state["seed_index"] = idx + 1

        subj = f"{random.choice(SUBJECTS)} [{now.strftime('%d/%m %H:%M')}]"
        body_text = (
            f"{random.choice(OPENERS)}\n\n"
            f"{random.choice(BODIES)}\n\n"
            f"{random.choice(CLOSINGS)}\n"
            f"{cfg.get('sender_name', cfg['sender_email'])}"
        )

        try:
            send_warmup_email(cfg, seed["email"], subj, body_text)
            state["sent_today"] += 1
            state["consecutive_errors"] = 0
            save_json(state_path, state)
            logging.info(
                "[%s] Dia %d | Enviado %d/%d para %s",
                args.label, day_num, state["sent_today"], daily_target, seed["email"]
            )
            process_seed_imap(cfg, seed)
        except Exception as exc:
            err_s = str(exc).lower()
            if "domain is not verified" in err_s or "sender domain is not verified" in err_s:
                logging.warning("[%s] Dominio ainda aguardando verificacao no relay (%s). Nova tentativa em 300s...", args.label, exc)
                time.sleep(300)
                continue
            state["consecutive_errors"] += 1
            save_json(state_path, state)
            logging.error("[%s] Erro ao enviar warm-up para %s: %s", args.label, seed["email"], exc)
            if any(tok in err_s for tok in ("550", "5.1.1", "554", "user unknown", "recipient address rejected", "no such user", "does not exist")):
                record_and_remove_bad_seed(seeds_path, seed["email"].strip().lower())

        if h_end >= 24:
            end_dt = (now + datetime.timedelta(days=1)).replace(hour=0, minute=0, second=0, microsecond=0)
        else:
            end_dt = now.replace(hour=h_end, minute=0, second=0, microsecond=0)
        rem_secs = max(60, int((end_dt - now).total_seconds()))
        rem_msgs = max(1, daily_target - state["sent_today"])
        base_delay = max(15, min(900, rem_secs // rem_msgs))
        jitter = random.uniform(0.7, 1.3)
        time.sleep(max(12, int(base_delay * jitter)))


if __name__ == "__main__":
    main()
WARMPY
chmod 750 /opt/mail-warmup/warmup-worker.py

cat <<'WARMPRIMSVC' > /etc/systemd/system/mail-warmup@.service
[Unit]
Description=Email Warm-up Worker (VPS Direto / Nao-Microsoft) - %i
After=network-online.target postfix.service dovecot.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/mail-warmup/%i
ExecStart=/usr/bin/python3 /opt/mail-warmup/warmup-worker.py --work-dir /opt/mail-warmup/%i --label vps-direct:%i
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
WARMPRIMSVC

cat <<'WARMBACKSVC' > /etc/systemd/system/mail-warmup-resend@.service
[Unit]
Description=Email Warm-up Worker (Relay Microsoft) - %i
After=network-online.target postfix.service dovecot.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/mail-warmup-resend/%i
ExecStart=/usr/bin/python3 /opt/mail-warmup/warmup-worker.py --work-dir /opt/mail-warmup-resend/%i --label relay-ms:%i
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
WARMBACKSVC

{
  for p_txt in "${WARMUP_POOLS[@]}"; do
    printf '%s\n' "$p_txt"
  done
} > /opt/mail-warmup/pools_5.txt
chmod 600 /opt/mail-warmup/pools_5.txt

python3 - "$DOMAINS_PIPE" "$PRIMARY_MAIL_HOST" "$DEFAULT_MAIL_PASS" "$PRIMARY_ENABLED" "$PRIMARY_HOST" "$PRIMARY_PORT" "$PRIMARY_API_KEY" "$PRIMARY_SMTP_USER" "$PRIMARY_SMTP_PASS" "$BACKUP_ENABLED" "$BACKUP_HOST" "$BACKUP_PORT" "$BACKUP_API_KEY" "$BACKUP_SMTP_USER" "$BACKUP_SMTP_PASS" "$WARMUP_SEEDS_INPUT" "$WARMUP_SEEDS_MS_POOL" "/opt/mail-warmup/pools_5.txt" <<'PYWORKERS'
import csv, glob, json, os, sys, urllib.request

(
    doms_pipe, mail_host, default_pass,
    prim_en, prim_host, prim_port, prim_api, prim_user, prim_pass,
    back_en, back_host, back_port, back_api, back_user, back_pass,
    seeds_in, ms_pool, pools_file
) = sys.argv[1:]

doms = [d.strip().lower() for d in doms_pipe.split("|") if d.strip()]
MS = {"hotmail.com", "outlook.com", "live.com", "msn.com", "hotmail.com.br", "outlook.com.br"}
def load_priority_seeds():
    found = []
    env_raw = os.environ.get("PRIORITY_SEEDS", "").strip()
    if env_raw:
        for tok in env_raw.replace(";", ",").split(","):
            em = tok.strip().lower()
            if "@" in em and em not in found:
                found.append(em)
    prio_file = "/opt/mail-warmup/priority_seeds.txt"
    if os.path.isfile(prio_file):
        with open(prio_file, "r", encoding="utf-8", errors="replace") as pf:
            for ln in pf:
                em = ln.strip().lower()
                if em and not em.startswith("#") and "@" in em and em not in found:
                    found.append(em)
    return found

PRIORITY_GMAILS = load_priority_seeds()
PRIORITY_SET = set(PRIORITY_GMAILS)

pools = []
if os.path.isfile(pools_file):
    with open(pools_file, "r", encoding="utf-8", errors="replace") as pf:
        for ln in pf:
            pools.append(ln.strip())

def infer_imap(email_addr, domain="", dom_mail_host=""):
    dom = email_addr.split("@")[-1].lower() if "@" in email_addr else ""
    if domain and (dom == domain or f"mail.{dom}" == dom_mail_host):
        return dom_mail_host
    if dom in ("gmail.com", "googlemail.com"):
        return "imap.gmail.com"
    if dom in ("outlook.com", "hotmail.com", "live.com", "msn.com"):
        return "outlook.office365.com"
    if dom in ("yahoo.com", "yahoo.com.br"):
        return "imap.mail.yahoo.com"
    if dom == "terra.com.br":
        return "imap.terra.com.br"
    return ""

def check_resend_verified_domains(api_key):
    verified = set()
    listed = set()
    if not api_key:
        return verified, listed
    try:
        req = urllib.request.Request(
            "https://api.resend.com/domains",
            headers={"Authorization": f"Bearer {api_key}", "User-Agent": "VPS-Mail-Setup/1.0"},
            method="GET",
        )
        with urllib.request.urlopen(req, timeout=8) as resp:
            data = json.loads(resp.read().decode("utf-8", errors="replace")).get("data", [])
            for it in data:
                nm = str(it.get("name", "")).strip().lower()
                st = str(it.get("status", "")).strip().lower()
                if nm:
                    listed.add(nm)
                    if st == "verified":
                        verified.add(nm)
    except Exception:
        pass
    return verified, listed

def check_smtp2go_verified_domains(api_key):
    verified = set()
    listed = set()
    if not api_key:
        return verified, listed
    try:
        req = urllib.request.Request(
            "https://api.smtp2go.com/v3/domain/view",
            data=json.dumps({"api_key": api_key}).encode("utf-8"),
            headers={"Content-Type": "application/json", "X-Smtp2go-Api-Key": api_key},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=8) as resp:
            body = json.loads(resp.read().decode("utf-8", errors="replace"))
            data = body.get("data", {})
            domains_arr = data.get("domains", []) if isinstance(data, dict) else []
            for it in domains_arr:
                d_obj = it.get("domain", it) if isinstance(it, dict) else {}
                if not isinstance(d_obj, dict):
                    continue
                full = str(d_obj.get("fulldomain") or d_obj.get("full_domain") or "").strip().lower()
                dn = str(d_obj.get("domain") or "").strip().lower()
                tl = str(d_obj.get("tld") or "").strip().lower()
                nm = full or (f"{dn}.{tl}" if dn and tl else dn)
                if nm:
                    listed.add(nm)
                    is_v = any([
                        d_obj.get("verified") is True,
                        d_obj.get("dkim_verified") is True,
                        d_obj.get("domain_verified") is True,
                        d_obj.get("is_verified") is True,
                        it.get("verified") is True if isinstance(it, dict) else False,
                        it.get("dkim_verified") is True if isinstance(it, dict) else False,
                        str(d_obj.get("status", "")).strip().lower() in ("verified", "active", "valid", "ok"),
                    ])
                    if is_v:
                        verified.add(nm)
    except Exception:
        pass
    return verified, listed

rs_verified, rs_listed = check_resend_verified_domains(back_api if back_en == "yes" else "")
s2_verified, s2_listed = check_smtp2go_verified_domains(prim_api if prim_en == "yes" else "")

has_s2go = (prim_en == "yes" and bool(prim_user and prim_pass))
has_resend = (back_en == "yes" and bool(back_pass))

bounced = set()
if os.path.isfile("/root/bounces.txt"):
    with open("/root/bounces.txt", "r", encoding="utf-8", errors="replace") as bf:
        for ln in bf:
            if "@" in ln:
                bounced.add(ln.strip().lower())

def build_preserved_seed_list(existing_list, extra_items=None, force_dict=False):
    # Detect format: list of strings vs list of dicts
    is_str_list = (
        not force_dict
        and isinstance(existing_list, list)
        and len(existing_list) > 0
        and all(isinstance(x, str) for x in existing_list)
    )

    prio_existing = {}
    rest_order = []
    rest_map = {}

    for it in (existing_list if isinstance(existing_list, list) else []):
        if isinstance(it, str):
            em = it.strip().lower()
            if "@" not in em:
                continue
            if em in PRIORITY_SET:
                prio_existing.setdefault(em, em)
            elif em not in rest_map:
                rest_map[em] = it.strip()
                rest_order.append(em)
        elif isinstance(it, dict):
            em = str(it.get("email", "")).strip().lower()
            if "@" not in em:
                continue
            if em in PRIORITY_SET:
                prio_existing.setdefault(em, it)
            elif em not in rest_map:
                rest_map[em] = it
                rest_order.append(em)

    for em, obj in (extra_items or []):
        em_l = em.strip().lower()
        if "@" not in em_l or em_l in PRIORITY_SET or em_l in rest_map:
            continue
        rest_map[em_l] = em_l if is_str_list else obj
        rest_order.append(em_l)

    out_items = []
    for _ in range(3):
        for em in PRIORITY_GMAILS:
            if is_str_list:
                out_items.append(em)
            else:
                cur = prio_existing.get(em)
                if isinstance(cur, dict):
                    out_items.append(dict(cur))
                else:
                    out_items.append({
                        "email": em,
                        "imap_host": "imap.gmail.com",
                        "imap_port": 993,
                        "imap_pass": "",
                        "enabled": True,
                    })

    for em in rest_order:
        val = rest_map[em]
        out_items.append(val if isinstance(val, str) else dict(val))
    return out_items

def write_seeds(out_path, raw_src, mode, domain, dom_mail_host):
    old_data = []
    if os.path.isfile(out_path):
        try:
            loaded = json.load(open(out_path, "r", encoding="utf-8"))
            if isinstance(loaded, list):
                old_data = loaded
        except Exception:
            old_data = []

    extras = []
    def add_item(em, ihost="", iport=993, ipass=""):
        em = em.strip().lower()
        if "@" not in em or em in bounced or em.startswith("contato@"):
            return
        dom = em.split("@")[-1]
        if mode == "microsoft_only" and dom not in MS:
            return
        if mode == "non_microsoft" and dom in MS:
            return
        extras.append((em, {
            "email": em,
            "imap_host": (ihost or infer_imap(em, domain, dom_mail_host)).strip(),
            "imap_port": int(iport or 993),
            "imap_pass": (ipass or "").strip(),
            "enabled": True,
        }))

    if raw_src and os.path.isfile(raw_src):
        with open(raw_src, "r", encoding="utf-8", errors="replace") as fh:
            for ln in fh:
                s = ln.strip()
                if not s or s.startswith("#"):
                    continue
                sep = ";" if ";" in s else ("\t" if "\t" in s else ("," if "," in s else "|"))
                parts = [p.strip() for p in next(csv.reader([s], delimiter=sep))]
                add_item(
                    parts[0] if len(parts) >= 1 else "",
                    parts[1] if len(parts) >= 2 else "",
                    int(parts[3]) if len(parts) >= 4 and parts[3].isdigit() else 993,
                    parts[2] if len(parts) >= 3 else "",
                )
    elif raw_src:
        for tok in raw_src.replace(";", ",").split(","):
            if "@" in tok:
                add_item(tok)

    merged = build_preserved_seed_list(old_data, extra_items=extras, force_dict=not os.path.isfile(out_path))
    tmp_path = f"{out_path}.tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(merged, f, indent=2, ensure_ascii=False)
    os.replace(tmp_path, out_path)
    os.chmod(out_path, 0o600)

for idx, d in enumerate(doms):
    dom_mh = f"mail.{d}"
    m_user = f"contato@{d}"
    p_dir = f"/opt/mail-warmup/{d}"
    b_dir = f"/opt/mail-warmup-resend/{d}"
    os.makedirs(p_dir, exist_ok=True)
    os.makedirs(b_dir, exist_ok=True)

    pool_src = seeds_in or (pools[idx % len(pools)] if pools else "")

    p_cfg = {
        "enabled": True,
        "smtp_host": dom_mh,
        "smtp_port": 587,
        "smtp_auth_user": m_user,
        "smtp_auth_password": default_pass,
        "sender_email": m_user,
        "sender_password": default_pass,
        "sender_name": f"Equipe {d}",
        "target_filter": "non_microsoft",
        "allow_self_signed_local": True,
        "active_hour_start": 0,
        "active_hour_end": 24,
        "ramp_schedule": {"1": 30, "2": 50, "3": 90, "4": 140, "5": 200, "6": 280, "7": 380, "8": 500, "9": 650, "10": 850},
        "max_daily_after_day10": 1000,
        "reply_probability": 0.45,
        "max_consecutive_errors": 5,
    }
    with open(f"{p_dir}/config.json", "w", encoding="utf-8") as f:
        json.dump(p_cfg, f, indent=2, ensure_ascii=False)
    os.chmod(f"{p_dir}/config.json", 0o600)
    write_seeds(f"{p_dir}/seeds.json", pool_src, "non_microsoft", d, dom_mh)

    chosen = None
    provider_name = ""
    if has_s2go and has_resend:
        if idx % 2 == 0:
            chosen = (prim_host, int(prim_port or 587), prim_user, prim_pass)
            provider_name = "smtp2go"
        else:
            chosen = (back_host, int(back_port or 587), back_user or "resend", back_pass)
            provider_name = "resend"
    elif has_s2go:
        chosen = (prim_host, int(prim_port or 587), prim_user, prim_pass)
        provider_name = "smtp2go"
    elif has_resend:
        chosen = (back_host, int(back_port or 587), back_user or "resend", back_pass)
        provider_name = "resend"

    relay_enabled = bool(chosen)

    r_cfg = {
        "enabled": relay_enabled,
        "smtp_host": chosen[0] if chosen else back_host,
        "smtp_port": chosen[1] if chosen else int(back_port or 587),
        "smtp_auth_user": chosen[2] if chosen else (back_user or "resend"),
        "smtp_auth_password": chosen[3] if chosen else back_pass,
        "sender_email": m_user,
        "sender_password": default_pass,
        "sender_name": f"Equipe {d}",
        "target_filter": "microsoft_only",
        "allow_self_signed_local": True,
        "active_hour_start": 0,
        "active_hour_end": 24,
        "ramp_schedule": {"1": 20, "2": 35, "3": 60, "4": 90, "5": 130, "6": 180, "7": 240, "8": 320, "9": 420, "10": 550},
        "max_daily_after_day10": 700,
        "reply_probability": 0.45,
        "max_consecutive_errors": 5,
    }
    with open(f"{b_dir}/config.json", "w", encoding="utf-8") as f:
        json.dump(r_cfg, f, indent=2, ensure_ascii=False)
    os.chmod(f"{b_dir}/config.json", 0o600)
    write_seeds(f"{b_dir}/seeds.json", seeds_in or ms_pool, "microsoft_only", d, dom_mh)

    for sp in (f"{p_dir}/state.json", f"{b_dir}/state.json"):
        if os.path.isfile(sp):
            try:
                st = json.load(open(sp, "r", encoding="utf-8"))
                if isinstance(st, dict):
                    st["consecutive_errors"] = 0
                    json.dump(st, open(sp, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
            except Exception:
                pass

# Also update any additional existing seeds.json files under /opt/mail-warmup* without deleting existing accounts
extra_seed_files = set(glob.glob("/opt/mail-warmup*/**/seeds.json", recursive=True) + glob.glob("/opt/mail-warmup*/seeds.json"))
for spath in sorted(extra_seed_files):
    if not os.path.isfile(spath):
        continue
    try:
        loaded = json.load(open(spath, "r", encoding="utf-8"))
        if isinstance(loaded, list) and PRIORITY_GMAILS:
            merged = build_preserved_seed_list(loaded)
            tmp_p = f"{spath}.tmp"
            with open(tmp_p, "w", encoding="utf-8") as fh:
                json.dump(merged, fh, indent=2, ensure_ascii=False)
            os.replace(tmp_p, spath)
            os.chmod(spath, 0o600)
    except Exception:
        pass
PYWORKERS

cat <<'PANELPY' > /opt/mail-dashboard/server.py
#!/usr/bin/env python3
import base64
import datetime
import glob
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import socket
import subprocess
import urllib.error
import urllib.request
from urllib.parse import urlparse

CONFIG_PATH = "/root/mail-setup.conf"
BOUNCE_FILE = "/root/bounces.txt"


def load_conf():
    conf = {
        "SERVER_IP": "",
        "DOMAINS_LIST": "",
        "DOMAIN": "",
        "MAIL_HOST": "",
        "PRIMARY_ENABLED": "no",
        "PRIMARY_HOST": "mail.smtp2go.com",
        "PRIMARY_PORT": "587",
        "PRIMARY_API_KEY": "",
        "PRIMARY_SMTP_USER": "",
        "PRIMARY_SMTP_PASS": "",
        "BACKUP_ENABLED": "no",
        "BACKUP_HOST": "smtp.resend.com",
        "BACKUP_PORT": "587",
        "BACKUP_API_KEY": "",
        "BACKUP_SMTP_USER": "resend",
        "BACKUP_SMTP_PASS": "",
        "PANEL_PORT": "8088",
        "PANEL_USER": "admin",
        "PANEL_PASS": "",
        "DEFAULT_MAIL_PASS": "",
        "DYNADOT_KEYS_LIST": "",
        "DYNADOT_MODES_LIST": "",
        "WARMUP_SEEDS_INPUT": "",
        "WARMUP_SEEDS_MS_POOL": "",
        "RUN_VERIFY_AT_END": "yes",
    }
    if os.path.isfile(CONFIG_PATH):
        with open(CONFIG_PATH, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                s = line.strip()
                if "=" in s and not s.startswith("#"):
                    k, v = s.split("=", 1)
                    conf[k.strip()] = v.strip().strip('"').strip("'")
    if not (conf.get("PANEL_USER") or "").strip():
        conf["PANEL_USER"] = "admin"
    if not (conf.get("PANEL_PASS") or "").strip():
        raise RuntimeError("PANEL_PASS nao definido em /root/mail-setup.conf")
    return conf


def save_conf(updates):
    conf = load_conf()
    for k, v in updates.items():
        if v is not None:
            conf[k] = str(v)
    lines = []
    for k, v in conf.items():
        safe_v = str(v).replace('"', "").replace("\n", "").replace("\r", "")
        lines.append(f'{k}="{safe_v}"')
    tmp = f"{CONFIG_PATH}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, CONFIG_PATH)
    os.chmod(CONFIG_PATH, 0o600)
    return conf


def get_domains(conf):
    raw = (conf.get("DOMAINS_LIST") or "").strip()
    if raw:
        doms = [d.strip().lower() for d in raw.split("|") if d.strip()]
        if doms:
            return doms
    d = (conf.get("DOMAIN") or "").strip().lower()
    return [d] if d else []


def run_cmd(args, timeout=8):
    try:
        res = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return res.returncode == 0, (res.stdout + "\n" + res.stderr).strip()
    except Exception as exc:
        return False, str(exc)


def dig_records(rtype, name, server="@1.1.1.1"):
    args = ["dig", "-4", "+short", "+time=2", "+tries=1"]
    if rtype == "-x":
        args.extend(["-x", name])
    else:
        args.extend([rtype, name])
    if server:
        args.append(server)
    _, out = run_cmd(args, timeout=4)
    return [ln.strip() for ln in out.splitlines() if ln.strip()]


def dig_txt_clean(qname, server="@1.1.1.1"):
    raw_lines = dig_records("TXT", qname, server=server)
    cleaned = []
    for raw in raw_lines:
        chunks = re.findall(r'"([^"]*)"', raw)
        joined = "".join(chunks) if chunks else raw.strip('"')
        joined = joined.strip()
        if joined:
            cleaned.append(joined)
    return cleaned


def tcp_reachable(host, port, timeout=2.5):
    try:
        with socket.create_connection((host, int(port)), timeout=timeout):
            return True, "TCP OK"
    except Exception as exc:
        return False, str(exc)


def check_smtp2go_api(api_key):
    key = (api_key or "").strip()
    if not key:
        return False, "SEM CHAVE", "Chave nao configurada", {}
    try:
        req = urllib.request.Request(
            "https://api.smtp2go.com/v3/domain/view",
            data=json.dumps({"api_key": key}).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "X-Smtp2go-Api-Key": key,
            },
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            body = json.loads(resp.read().decode("utf-8", errors="replace"))
            dom_map = {}
            data = body.get("data", {})
            domains_arr = data.get("domains", []) if isinstance(data, dict) else []
            for it in domains_arr:
                d_obj = it.get("domain", it) if isinstance(it, dict) else {}
                if not isinstance(d_obj, dict):
                    continue
                full = str(d_obj.get("fulldomain") or d_obj.get("full_domain") or "").strip().lower()
                dn = str(d_obj.get("domain") or "").strip().lower()
                tl = str(d_obj.get("tld") or "").strip().lower()
                nm = full or (f"{dn}.{tl}" if dn and tl else dn)
                if nm:
                    dkim_v = bool(d_obj.get("dkim_verified") or (isinstance(it, dict) and it.get("dkim_verified")))
                    rpath_v = bool(d_obj.get("rpath_verified") or (isinstance(it, dict) and it.get("rpath_verified")))
                    gen_v = bool(d_obj.get("verified") is True or str(d_obj.get("status", "")).lower() in ("verified", "active", "valid", "ok"))
                    dom_map[nm] = {
                        "present": True,
                        "verified": dkim_v or gen_v,
                        "dkim_verified": dkim_v,
                        "rpath_verified": rpath_v,
                    }
            if resp.status in (200, 201):
                return True, "OK", "API SMTP2GO OK", dom_map
            return False, f"ERRO API ({resp.status})", f"HTTP {resp.status}", dom_map
    except urllib.error.HTTPError as exc:
        return False, f"ERRO API ({exc.code})", f"HTTP {exc.code}", {}
    except socket.timeout:
        return False, "ERRO API (TIMEOUT)", "Timeout", {}
    except Exception as exc:
        return False, "ERRO API", str(exc), {}


def check_resend_api(api_key):
    key = (api_key or "").strip()
    if not key:
        return False, "SEM CHAVE", "Chave nao configurada", {}
    try:
        req = urllib.request.Request(
            "https://api.resend.com/domains",
            headers={
                "Authorization": f"Bearer {key}",
                "User-Agent": "VPS-Mail-Monitor/1.0",
            },
            method="GET",
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            body = json.loads(resp.read().decode("utf-8", errors="replace"))
            dom_map = {}
            for it in body.get("data", []):
                nm = str(it.get("name", "")).strip().lower()
                st = str(it.get("status", "")).strip().lower()
                if nm:
                    dom_map[nm] = {"present": True, "verified": st == "verified", "status": st}
            if resp.status in (200, 201):
                return True, "OK", "API Resend OK", dom_map
            return False, f"ERRO API ({resp.status})", f"HTTP {resp.status}", dom_map
    except urllib.error.HTTPError as exc:
        return False, f"ERRO API ({exc.code})", f"HTTP {exc.code}", {}
    except socket.timeout:
        return False, "ERRO API (TIMEOUT)", "Timeout", {}
    except Exception as exc:
        return False, "ERRO API", str(exc), {}


def inspect_tls_endpoint(host, port, starttls=False):
    try:
        if starttls:
            args = ["openssl", "s_client", "-starttls", "smtp", "-connect", f"127.0.0.1:{port}", "-servername", host]
        else:
            args = ["openssl", "s_client", "-connect", f"127.0.0.1:{port}", "-servername", host]
        p1 = subprocess.run(args, input="", capture_output=True, text=True, timeout=5)
        p2 = subprocess.run(
            ["openssl", "x509", "-noout", "-subject", "-enddate", "-ext", "subjectAltName"],
            input=p1.stdout, capture_output=True, text=True, timeout=3
        )
        txt = (p2.stdout or "").strip()
        if not txt:
            return {"ok": False, "subject": "N/A", "sans": [], "days_left": None, "self_signed": False, "covers_host": False}
        subj = ""
        days_left = None
        sans = []
        for ln in txt.splitlines():
            s = ln.strip()
            if s.startswith("subject="):
                subj = s
            elif s.startswith("notAfter="):
                dt_str = s.split("=", 1)[1].strip()
                for fmt in ("%b %d %H:%M:%S %Y %Z", "%b  %d %H:%M:%S %Y %Z"):
                    try:
                        exp = datetime.datetime.strptime(dt_str, fmt)
                        days_left = (exp - datetime.datetime.utcnow()).days
                        break
                    except Exception:
                        pass
            elif "DNS:" in s:
                sans.extend([m.lower() for m in re.findall(r"DNS:([^,\s]+)", s)])
        cn_match = re.search(r"CN\s*=\s*([^,/\s]+)", subj)
        cn_val = cn_match.group(1).strip().lower() if cn_match else ""
        covers_host = (host.lower() in sans) or (cn_val == host.lower())
        self_signed = ("ubuntu" in subj.lower() or "debian" in subj.lower() or (not sans and "mail." not in cn_val))
        ok = covers_host and not self_signed and (days_left is None or days_left > 7)
        return {
            "ok": ok,
            "subject": subj or "N/A",
            "sans": sans,
            "days_left": days_left,
            "self_signed": self_signed,
            "covers_host": covers_host,
        }
    except Exception:
        return {"ok": False, "subject": "Erro TLS", "sans": [], "days_left": None, "self_signed": False, "covers_host": False}


def check_dnsbl(server_ip):
    if not server_ip or not re.match(r"^\d+\.\d+\.\d+\.\d+$", server_ip):
        return []
    rev = ".".join(reversed(server_ip.split(".")))
    zones = [
        ("Spamhaus ZEN", "zen.spamhaus.org"),
        ("SpamCop", "bl.spamcop.net"),
        ("Barracuda", "b.barracudacentral.org"),
    ]
    results = []
    for label, zone in zones:
        ans = dig_records("A", f"{rev}.{zone}", server="")
        # Ignore 127.255.* (query blocked/rate-limit codes from public resolvers)
        real_hits = [a for a in ans if a.startswith("127.0.") and not a.startswith("127.255.")]
        results.append({
            "name": label,
            "zone": zone,
            "listed": bool(real_hits),
            "codes": real_hits,
            "status": "LISTADO" if real_hits else "LIMPO",
        })
    return results


def get_local_dkim_info(domain):
    txt_path = f"/etc/opendkim/keys/{domain}/default.txt"
    priv_path = f"/etc/opendkim/keys/{domain}/default.private"
    priv_ok = os.path.isfile(priv_path) and os.path.getsize(priv_path) > 0
    txt_ok = os.path.isfile(txt_path)
    local_p = ""
    if txt_ok:
        try:
            raw = open(txt_path, "r", encoding="utf-8", errors="replace").read()
            joined = "".join(re.findall(r'"([^"]*)"', raw)) or raw
            m = re.search(r"p=([A-Za-z0-9+/=\s]+)", joined)
            if m:
                local_p = re.sub(r"\s+", "", m.group(1))
        except Exception:
            pass
    in_keytable = False
    in_signtable = False
    try:
        if os.path.isfile("/etc/opendkim/KeyTable"):
            kt = open("/etc/opendkim/KeyTable", "r", encoding="utf-8", errors="replace").read().lower()
            in_keytable = (f"default._domainkey.{domain}".lower() in kt)
        if os.path.isfile("/etc/opendkim/SigningTable"):
            st = open("/etc/opendkim/SigningTable", "r", encoding="utf-8", errors="replace").read().lower()
            in_signtable = (f"@{domain}".lower() in st)
    except Exception:
        pass
    return {
        "priv_ok": priv_ok,
        "txt_ok": txt_ok,
        "local_p": local_p,
        "in_tables": in_keytable and in_signtable,
    }


def read_mail_log_text(lines=500, units=("postfix",)):
    raw = ""
    if os.path.isfile("/var/log/mail.log") and os.path.getsize("/var/log/mail.log") > 0:
        _, raw = run_cmd(["tail", "-n", str(lines), "/var/log/mail.log"], timeout=6)
    if not raw.strip():
        cmd = ["journalctl"]
        for u in units:
            cmd.extend(["-u", u])
        cmd.extend(["-n", str(lines), "--no-pager"])
        _, raw = run_cmd(cmd, timeout=6)
        if not raw.strip() and units != ("postfix",):
            _, raw = run_cmd(["journalctl", "-u", "postfix", "-n", str(lines), "--no-pager"], timeout=6)
    return raw


def scan_mail_log_anomalies():
    raw = read_mail_log_text(lines=500, units=("postfix",))
    low = raw.lower()
    anomalies = []
    if "connection timed out" in low and ":25" in low:
        anomalies.append(("CRITICO", "Rede / Porta 25", "Timeout na porta 25 de saida detectado nos logs do Postfix. Verifique se o provedor da VPS bloqueia a porta 25."))
    if "authentication failed" in low or "sasl authentication failed" in low:
        anomalies.append(("CRITICO", "Relay SMTP", "Falha de autenticacao SASL com relay SMTP detectada nos logs. Revise usuario/senha do SMTP2GO ou Resend."))
    if "relay access denied" in low:
        anomalies.append(("ATENCAO", "Postfix / Relay", "Erro 'Relay access denied' recente nos logs do Postfix."))
    if "loops back to myself" in low:
        anomalies.append(("ATENCAO", "Postfix / MX", "Aviso 'mail loops back to myself' detectado nos logs."))
    return anomalies


def parse_postfix_deliveries(limit=300, domains=None):
    raw = read_mail_log_text(lines=4000, units=("postfix",))

    local_suffixes = tuple(f"@{d}" for d in (domains or []))
    events = []
    senders = {}
    re_to = re.compile(
        r"^(?P<ts>.+?)\s+\S+\s+postfix/[\w-]+\[\d+\]:\s+(?P<qid>[A-Za-z0-9]+):\s+to=<(?P<to>[^>]+)>,\s+relay=(?P<relay>[^,]+),.*?\bstatus=(?P<status>sent|bounced|deferred|expired)\b(?:\s+\((?P<detail>[^)]+)\))?"
    )
    re_from = re.compile(r"\bpostfix/[\w-]+\[\d+\]:\s+(?P<qid>[A-Za-z0-9]+):\s+from=<(?P<from>[^>]*)>")

    for line in raw.splitlines():
        m_from = re_from.search(line)
        if m_from:
            senders[m_from.group("qid")] = m_from.group("from")

        m = re_to.search(line)
        if m:
            qid = m.group("qid")
            to_addr = m.group("to").strip().lower()
            relay = m.group("relay").strip()
            status = m.group("status").strip().lower()
            detail = (m.group("detail") or "").strip()
            if relay in ("virtual", "lmtp") and local_suffixes and to_addr.endswith(local_suffixes):
                continue
            via = "Relay Microsoft" if ("smtp2go" in relay or "resend" in relay) else ("VPS Direto" if relay not in ("virtual", "lmtp") else "Local")
            ui_status = "Delivered" if status == "sent" else ("Bounced" if status in ("bounced", "expired") else "Deferred")
            events.append({
                "qid": qid,
                "ts": m.group("ts").strip(),
                "from": senders.get(qid, ""),
                "to": to_addr,
                "via": via,
                "relay": relay,
                "status": ui_status,
                "detail": detail,
            })

    events.reverse()
    return events[:limit]


def find_seed_files():
    paths = set()
    for pat in ("/opt/mail-warmup*/*/seeds.json", "/opt/mail-warmup*/*.json", "/root/*seed*.json"):
        for p in glob.glob(pat):
            if os.path.isfile(p) and "config" not in os.path.basename(p) and "state" not in os.path.basename(p):
                paths.add(p)
    return sorted(paths)


def get_bounced_and_seed_stats(domains=None):
    bounced_set = set()
    local_suffixes = tuple(f"@{d}" for d in (domains or []))

    if os.path.isfile(BOUNCE_FILE):
        with open(BOUNCE_FILE, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                addr = line.strip().lower()
                if "@" in addr and not (local_suffixes and addr.endswith(local_suffixes)):
                    bounced_set.add(addr)

    for ev in parse_postfix_deliveries(600, domains=domains):
        to_addr = (ev.get("to") or "").strip().lower()
        detail = (ev.get("detail") or "").lower()
        if ev["status"] == "Bounced" and "@" in to_addr:
            if "loops back to myself" in detail or (local_suffixes and to_addr.endswith(local_suffixes)):
                continue
            bounced_set.add(to_addr)

    seed_files = find_seed_files()
    active_seeds = 0
    disabled_seeds = 0
    for path in seed_files:
        try:
            with open(path, "r", encoding="utf-8") as f:
                items = json.load(f)
            if isinstance(items, list):
                for it in items:
                    if isinstance(it, str) and "@" in it:
                        active_seeds += 1
                    elif isinstance(it, dict) and "@" in str(it.get("email", "")):
                        if it.get("enabled") is False:
                            disabled_seeds += 1
                        else:
                            active_seeds += 1
        except Exception:
            pass

    return {
        "bounced_count": len(bounced_set),
        "bounced_emails": sorted(bounced_set),
        "active_seeds": active_seeds,
        "disabled_seeds": disabled_seeds,
        "seed_files_count": len(seed_files),
    }


def clean_bounced_emails(emails_list, delete_completely=True):
    targets = {str(e).strip().lower() for e in (emails_list or []) if "@" in str(e)}
    if not targets:
        return {"affected_items": 0, "files_updated": 0, "message": "Nenhum e-mail valido informado."}

    existing_bounces = set()
    if os.path.isfile(BOUNCE_FILE):
        with open(BOUNCE_FILE, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if "@" in line:
                    existing_bounces.add(line.strip().lower())
    existing_bounces.update(targets)
    with open(BOUNCE_FILE, "w", encoding="utf-8") as f:
        for addr in sorted(existing_bounces):
            f.write(addr + "\n")

    files_updated = 0
    affected_items = 0
    for path in find_seed_files():
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, list):
                continue
            if delete_completely:
                new_data = [
                    x for x in data
                    if not (isinstance(x, dict) and str(x.get("email", "")).strip().lower() in targets)
                ]
                diff = len(data) - len(new_data)
            else:
                diff = 0
                new_data = []
                for x in data:
                    if isinstance(x, dict) and str(x.get("email", "")).strip().lower() in targets:
                        if x.get("enabled") is not False:
                            x["enabled"] = False
                            diff += 1
                    new_data.append(x)
            if diff > 0:
                tmp = f"{path}.tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(new_data, f, indent=2, ensure_ascii=False)
                os.replace(tmp, path)
                files_updated += 1
                affected_items += diff
        except Exception:
            pass

    if affected_items > 0:
        subprocess.run(["systemctl", "restart", "--no-block", "mail-warmup@*", "mail-warmup-resend@*"], check=False)

    return {
        "affected_items": affected_items,
        "files_updated": files_updated,
        "message": f"Concluido: {affected_items} registro(s) alterado(s) em {files_updated} arquivo(s).",
    }


def get_system_metrics():
    load1, load5, load15 = os.getloadavg()
    mem_total = 0
    mem_avail = 0
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    mem_total = int(line.split()[1])
                elif line.startswith("MemAvailable:"):
                    mem_avail = int(line.split()[1])
    except Exception:
        pass
    mem_pct = round(((mem_total - mem_avail) / mem_total) * 100, 1) if mem_total > 0 else 0.0

    disk_pct = "N/A"
    disk_free = "N/A"
    try:
        st = os.statvfs("/")
        total_b = st.f_blocks * st.f_frsize
        free_b = st.f_bavail * st.f_frsize
        if total_b > 0:
            disk_pct = f"{round(((total_b - free_b) / total_b) * 100, 1)}%"
            disk_free = f"{round(free_b / (1024**3), 1)} GB"
    except Exception:
        pass

    _, q_out = run_cmd(["postqueue", "-p"], timeout=4)
    queue_count = 0
    if "Mail queue is empty" not in q_out:
        queue_count = sum(1 for ln in q_out.splitlines() if re.match(r"^[A-F0-9]{6,}", ln.strip()))

    _, up_out = run_cmd(["uptime", "-p"], timeout=4)
    return {
        "load": f"{load1:.2f} / {load5:.2f} / {load15:.2f}",
        "mem_pct": f"{mem_pct}%",
        "disk_pct": disk_pct,
        "disk_free": disk_free,
        "queue_count": queue_count,
        "uptime": up_out.replace("up ", "") if up_out else "N/A",
    }


def get_full_status(conf):
    domains = get_domains(conf)
    server_ip = (conf.get("SERVER_IP") or "").strip()
    mail_host = (conf.get("MAIL_HOST") or (f"mail.{domains[0]}" if domains else "localhost")).strip()
    panel_port = int(conf.get("PANEL_PORT") or "8088")

    _, pf_myhost = run_cmd(["postconf", "-h", "myhostname"], timeout=3)
    pf_myhost = pf_myhost.strip().rstrip(".")

    issues = []

    def add_issue(severity, target, title, action):
        issues.append({
            "severity": severity,
            "target": target,
            "title": title,
            "action": action,
        })

    _, listening_raw = run_cmd(["ss", "-tulpn"], timeout=4)
    core_services = ["postfix", "dovecot", "opendkim", "fail2ban", "mail-dashboard"]
    services_status = []
    for svc in core_services:
        active, _ = run_cmd(["systemctl", "is-active", "--quiet", svc], timeout=4)
        services_status.append({
            "name": svc,
            "role": "core",
            "status": "OK" if active else "FALHA",
        })
        if not active:
            add_issue("CRITICO", svc, f"Servico '{svc}' esta parado na VPS.", "Clique em 'Reiniciar Postfix/Dovecot/DKIM' em Controles Rapidos.")

    if not os.path.exists("/var/spool/postfix/opendkim/opendkim.sock"):
        add_issue("CRITICO", "OpenDKIM", "Socket OpenDKIM ausente (/var/spool/postfix/opendkim/opendkim.sock). E-mails podem sair sem assinatura DKIM.", "Reinicie os servicos core em Controles Rapidos.")
    if not os.path.exists("/var/spool/postfix/private/auth"):
        add_issue("CRITICO", "Dovecot SASL", "Socket SASL ausente (/var/spool/postfix/private/auth). Clientes nao conseguirao autenticar SMTP.", "Reinicie Postfix/Dovecot em Controles Rapidos.")

    warmup_workers = []
    for d in domains:
        for base, svc_pfx, label_mode in (
            ("/opt/mail-warmup", "mail-warmup", "VPS Direto (Nao-MS)"),
            ("/opt/mail-warmup-resend", "mail-warmup-resend", None),
        ):
            p_ok, _ = run_cmd(["systemctl", "is-active", "--quiet", f"{svc_pfx}@{d}.service"], timeout=4)
            st_data, cfg_data = {}, {}
            seeds_active = 0
            try:
                with open(f"{base}/{d}/state.json", "r", encoding="utf-8") as f:
                    st_data = json.load(f)
            except Exception:
                pass
            try:
                with open(f"{base}/{d}/config.json", "r", encoding="utf-8") as f:
                    cfg_data = json.load(f)
            except Exception:
                pass
            try:
                with open(f"{base}/{d}/seeds.json", "r", encoding="utf-8") as f:
                    arr = json.load(f)
                    if isinstance(arr, list):
                        seeds_active = sum(
                            1 for x in arr
                            if (isinstance(x, str) and "@" in x) or (isinstance(x, dict) and x.get("enabled") is not False and "@" in str(x.get("email", "")))
                        )
            except Exception:
                pass

            w_mode = label_mode or f"Relay MS ({cfg_data.get('smtp_host', 'relay')})"
            w_status = "OK" if p_ok else ("PAUSADO" if cfg_data.get("enabled") is False else "FALHA")
            errs = int(st_data.get("consecutive_errors", 0) or 0)
            warmup_workers.append({
                "domain": d,
                "worker": f"{svc_pfx}@{d}",
                "mode": w_mode,
                "status": w_status,
                "sent_today": st_data.get("sent_today", 0),
                "errors": errs,
                "seeds_active": seeds_active,
            })
            if w_status == "FALHA":
                add_issue("CRITICO", f"{svc_pfx}@{d}", f"Worker de aquecimento '{svc_pfx}@{d}' inativo apesar de habilitado.", "Use 'Reiniciar Warm-up' em Controles Rapidos.")
            elif w_status == "PAUSADO" and (cfg_data.get("smtp_auth_password") or "").strip():
                add_issue("ATENCAO", f"{svc_pfx}@{d}", f"Worker '{svc_pfx}@{d}' esta PAUSADO (enabled=false) mesmo com relay configurado.", "Clique em 'Reiniciar Warm-up' ou 'Revalidar dominios' em Controles Rapidos.")
            if errs >= 3:
                add_issue("ATENCAO", f"{svc_pfx}@{d}", f"Worker acumulou {errs} erros consecutivos hoje.", "Verifique os logs do warm-up ou clique em 'Aplicar limite e zerar erros'.")
            if w_status == "OK" and seeds_active == 0 and svc_pfx == "mail-warmup":
                add_issue("ATENCAO", f"{svc_pfx}@{d}", "Nenhum e-mail seed ativo na base deste worker.", "Adicione seeds ou confira /root/bounces.txt.")

    ports_status = []
    for pt in [25, 465, 587, 993, panel_port]:
        listening = bool(re.search(rf":{pt}\b", listening_raw))
        ports_status.append({
            "port": pt,
            "status": "OK" if listening else "FECHADA",
        })
        if not listening:
            add_issue("CRITICO", f"TCP {pt}", f"Porta TCP {pt} nao esta escutando na VPS.", "Reinicie Postfix/Dovecot ou confira erros no journalctl.")

    # PTR & FCrDNS global
    ptr_list = dig_records("-x", server_ip) if server_ip else []
    ptr_val = ptr_list[-1].rstrip(".") if ptr_list else ""
    ptr_fwd_list = dig_records("A", ptr_val) if ptr_val else []
    ptr_fwd_ip = ptr_fwd_list[-1] if ptr_fwd_list else ""
    fcrdns_ok = bool(server_ip and ptr_val and (server_ip in ptr_fwd_list))
    helo_matches_ptr = bool(ptr_val and pf_myhost and ptr_val.lower() == pf_myhost.lower())

    if not ptr_val:
        add_issue("CRITICO", "PTR / Reverso", f"IP {server_ip} nao possui registro reverso PTR configurado.", f"Configure o PTR no painel do provedor da VPS apontando para {mail_host}.")
    elif not fcrdns_ok:
        add_issue("CRITICO", "FCrDNS", f"PTR aponta para '{ptr_val}', mas o A de '{ptr_val}' resolve para '{ptr_fwd_ip or 'vazio'}' em vez de {server_ip}.", f"Ajuste o DNS A de '{ptr_val}' para {server_ip} ou corrija o PTR.")
    elif not helo_matches_ptr:
        add_issue("ATENCAO", "HELO / PTR", f"PTR atual ('{ptr_val}') diverge do myhostname do Postfix ('{pf_myhost}').", f"Alinhe o PTR no painel da VPS com {pf_myhost} ou ajuste myhostname.")

    # Relays API & status
    s2go_host = (conf.get("PRIMARY_HOST") or "mail.smtp2go.com").strip()
    s2go_port = int(conf.get("PRIMARY_PORT") or "587")
    s2go_tcp, s2go_tcp_msg = tcp_reachable(s2go_host, s2go_port)
    s2go_api_ok, s2go_api_label, s2go_api_detail, s2go_domains_map = check_smtp2go_api(conf.get("PRIMARY_API_KEY") or "")

    resend_host = (conf.get("BACKUP_HOST") or "smtp.resend.com").strip()
    resend_port = int(conf.get("BACKUP_PORT") or "587")
    resend_tcp, resend_tcp_msg = tcp_reachable(resend_host, resend_port)
    resend_api_ok, resend_api_label, resend_api_detail, resend_domains_map = check_resend_api(conf.get("BACKUP_API_KEY") or "")

    s2go_en = conf.get("PRIMARY_ENABLED") == "yes"
    resend_en = conf.get("BACKUP_ENABLED") == "yes"

    s2go_status = "DESATIVADO" if not s2go_en else ("OK" if (s2go_tcp and s2go_api_ok) else "FALHA")
    resend_status = "DESATIVADO" if not resend_en else ("OK" if (resend_tcp and resend_api_ok) else "FALHA")

    if s2go_en and not s2go_tcp:
        add_issue("CRITICO", "SMTP2GO", f"Sem conectividade TCP com {s2go_host}:{s2go_port} ({s2go_tcp_msg}).", "Verifique firewall de saida da VPS.")
    if s2go_en and not s2go_api_ok:
        add_issue("ATENCAO", "SMTP2GO API", f"Falha ao validar API SMTP2GO: {s2go_api_detail}.", "Confira a API Key na aba Controles Rapidos.")
    if resend_en and not resend_tcp:
        add_issue("CRITICO", "Resend", f"Sem conectividade TCP com {resend_host}:{resend_port} ({resend_tcp_msg}).", "Verifique firewall de saida da VPS.")
    if resend_en and not resend_api_ok:
        add_issue("ATENCAO", "Resend API", f"Falha ao validar API Resend: {resend_api_detail}.", "Confira a API Key na aba Controles Rapidos.")

    relays_status = [
        {
            "name": "SMTP2GO (Primario)",
            "enabled": s2go_en,
            "host": f"{s2go_host}:{s2go_port}",
            "user": conf.get("PRIMARY_SMTP_USER") or "nao informado",
            "tcp_ok": s2go_tcp,
            "tcp_msg": s2go_tcp_msg,
            "api_ok": s2go_api_ok,
            "api_label": s2go_api_label,
            "api_detail": s2go_api_detail,
            "status": s2go_status,
        },
        {
            "name": "Resend (Backup / Relay)",
            "enabled": resend_en,
            "host": f"{resend_host}:{resend_port}",
            "user": conf.get("BACKUP_SMTP_USER") or "resend",
            "tcp_ok": resend_tcp,
            "tcp_msg": resend_tcp_msg,
            "api_ok": resend_api_ok,
            "api_label": resend_api_label,
            "api_detail": resend_api_detail,
            "status": resend_status,
        },
    ]

    # Per-domain checks: DNS, SPF alignment, DKIM key match, DMARC, PTR alignment, TLS SAN/expiry, Provider verification
    tls_info = {
        "host": mail_host,
        "port_993": inspect_tls_endpoint(mail_host, 993, starttls=False)["subject"],
        "port_587": inspect_tls_endpoint(mail_host, 587, starttls=True)["subject"],
        "port_465": inspect_tls_endpoint(mail_host, 465, starttls=False)["subject"],
    }

    _, mydest_raw = run_cmd(["postconf", "-h", "mydestination"], timeout=3)
    mydest_low = mydest_raw.lower()
    vdom_raw = ""
    for vpath in ("/etc/postfix/virtual_domains", "/etc/postfix/virtual_mailbox_domains"):
        if os.path.isfile(vpath):
            try:
                vdom_raw += "\n" + open(vpath, "r", encoding="utf-8", errors="replace").read().lower()
            except Exception:
                pass
    dovecot_users_raw = ""
    if os.path.isfile("/etc/dovecot/users"):
        try:
            dovecot_users_raw = open("/etc/dovecot/users", "r", encoding="utf-8", errors="replace").read().lower()
        except Exception:
            pass

    dns_domains = []
    tls_domains = []
    for d in domains:
        mh = f"mail.{d}"
        a_list = dig_records("A", mh)
        mx_list = dig_records("MX", d)
        txt_list = dig_txt_clean(d)
        dkim_list = dig_txt_clean(f"default._domainkey.{d}")
        dmarc_list = dig_txt_clean(f"_dmarc.{d}")

        a_ip = a_list[-1] if a_list else ""
        mx_v = mx_list[-1] if mx_list else ""
        spf_recs = [ln for ln in txt_list if "v=spf1" in ln.lower()]
        spf_v = spf_recs[0] if spf_recs else ""
        dkim_recs = [ln for ln in dkim_list if "v=dkim1" in ln.lower() or "p=" in ln.lower()]
        dkim_v = dkim_recs[0] if dkim_recs else (" ".join(dkim_list))
        dmarc_recs = [ln for ln in dmarc_list if "v=dmarc1" in ln.lower()]
        dmarc_v = dmarc_recs[0] if dmarc_recs else (" ".join(dmarc_list))

        a_ok = (a_ip == server_ip) if server_ip else False
        mx_ok = (mh.lower() in mx_v.lower())

        spf_low = spf_v.lower()
        spf_has_ip = bool(spf_v and server_ip and re.search(rf"(?i)\bip4:{re.escape(server_ip)}(?:/32)?\b", spf_low))
        spf_has_s2go = bool(spf_v and "smtp2go.com" in spf_low)
        spf_has_resend = bool(spf_v and "resend.com" in spf_low)
        spf_has_plus_all = bool(spf_v and re.search(r"(?:^|\s)\+all(?:\s|$)", spf_low))
        spf_missing = []
        if not spf_v:
            spf_ok = False
        else:
            if server_ip and not spf_has_ip:
                spf_missing.append(f"ip4:{server_ip}")
            if s2go_en and not spf_has_s2go:
                spf_missing.append("include:spf.smtp2go.com")
            if resend_en and not spf_has_resend:
                spf_missing.append("include:spf.resend.com")
            spf_ok = (len(spf_missing) == 0) and (len(spf_recs) == 1) and not spf_has_plus_all

        local_dkim = get_local_dkim_info(d)
        local_dkim_priv = local_dkim["priv_ok"]
        local_dkim_p = local_dkim["local_p"]
        local_dkim_tables = local_dkim["in_tables"]
        dns_dkim_m = re.search(r"p=([A-Za-z0-9+/=\s]*)", dkim_v)
        dns_dkim_p = re.sub(r"\s+", "", dns_dkim_m.group(1)) if dns_dkim_m else ""
        dkim_revoked = bool(dkim_v and dns_dkim_m and not dns_dkim_p)
        dkim_matches_local = bool(local_dkim_p and dns_dkim_p and local_dkim_p == dns_dkim_p)
        dkim_ok = bool(dkim_v) and bool(dns_dkim_p) and local_dkim_priv and local_dkim_tables and (dkim_matches_local if local_dkim_p else True)

        dmarc_low = dmarc_v.lower()
        dmarc_pol_m = re.search(r"\bp=(none|quarantine|reject)\b", dmarc_low)
        dmarc_policy = dmarc_pol_m.group(1) if dmarc_pol_m else ""
        dmarc_has_rua = ("rua=" in dmarc_low)
        dmarc_ok = ("v=dmarc1" in dmarc_low) and bool(dmarc_policy) and (len(dmarc_recs) == 1)
        ptr_dom_match = bool(ptr_val and ptr_val.lower() == mh.lower())

        postfix_dom_ok = (d.lower() in mydest_low) or (bool(re.search(rf"(?m)^\s*{re.escape(d.lower())}\b", vdom_raw)) if vdom_raw else True)
        dovecot_dom_ok = (f"@{d.lower()}:" in dovecot_users_raw) if dovecot_users_raw else True

        tls_993 = inspect_tls_endpoint(mh, 993, starttls=False)
        tls_587 = inspect_tls_endpoint(mh, 587, starttls=True)
        tls_ok = tls_993["ok"] and tls_587["ok"]
        tls_domains.append({
            "domain": d,
            "mail_host": mh,
            "ok": tls_ok,
            "covers_host": tls_993["covers_host"] and tls_587["covers_host"],
            "self_signed": tls_993["self_signed"] or tls_587["self_signed"],
            "days_left": tls_993["days_left"],
            "subject": tls_993["subject"],
        })

        s2_info = s2go_domains_map.get(d, {})
        rs_info = resend_domains_map.get(d, {})
        prov_notes = []
        prov_ok = True
        if s2go_en and s2go_domains_map:
            if not s2_info.get("present"):
                prov_ok = False
                prov_notes.append("SMTP2GO: ausente")
            elif not s2_info.get("verified"):
                prov_ok = False
                prov_notes.append("SMTP2GO: pendente")
            else:
                prov_notes.append("SMTP2GO: OK")
        if resend_en and resend_domains_map:
            if not rs_info.get("present"):
                prov_ok = False
                prov_notes.append("Resend: ausente")
            elif not rs_info.get("verified"):
                prov_ok = False
                prov_notes.append(f"Resend: {rs_info.get('status') or 'pendente'}")
            else:
                prov_notes.append("Resend: OK")

        if not a_ok:
            add_issue("CRITICO", d, f"DNS A de '{mh}' esperado {server_ip}, obtido '{a_ip or 'vazio'}'.", "Atualize o registro A na Dynadot/provedor DNS.")
        if not mx_ok:
            add_issue("CRITICO", d, f"DNS MX de '{d}' nao aponta para '{mh}' (atual: '{mx_v or 'vazio'}').", "Corrija o MX prioridade 10 para mail." + d)
        if not spf_v:
            add_issue("CRITICO", d, f"Registro SPF ausente em '{d}'.", f"Publique TXT @ com v=spf1 mx ip4:{server_ip} include:spf.smtp2go.com include:spf.resend.com ~all")
        else:
            if len(spf_recs) > 1:
                add_issue("CRITICO", d, f"Existem {len(spf_recs)} registros SPF em '{d}' (RFC 7208 causa PermError).", "Mescle todos os mecanismos em um unico registro TXT v=spf1.")
            if spf_has_plus_all:
                add_issue("CRITICO", d, f"SPF de '{d}' usa '+all' (permite qualquer IP enviar em seu nome).", "Troque '+all' por '~all' ou '-all'.")
            if spf_missing:
                add_issue("ATENCAO", d, f"SPF de '{d}' esta incompleto (faltando: {', '.join(spf_missing)}).", "Inclua os mecanismos ausentes no TXT SPF para evitar rejeicao.")
        if not dkim_v:
            add_issue("CRITICO", d, f"Registro DNS DKIM (default._domainkey.{d}) ausente.", "Publique a chave publica de /etc/opendkim/keys/" + d + "/default.txt.")
        elif dkim_revoked:
            add_issue("CRITICO", d, f"Registro DNS DKIM de '{d}' esta com 'p=' vazio (chave revogada).", "Republique a chave publica correta de /etc/opendkim/keys/" + d + "/default.txt.")
        else:
            if not local_dkim_priv or not local_dkim_tables:
                add_issue("CRITICO", d, f"OpenDKIM local incompleto para '{d}' (chave privada: {'Sim' if local_dkim_priv else 'Nao'}, KeyTable/SigningTable: {'Sim' if local_dkim_tables else 'Nao'}).", "Rode o instalador ou gere as chaves OpenDKIM do dominio.")
            elif local_dkim_p and not dkim_matches_local:
                add_issue("CRITICO", d, f"Chave DKIM publicada no DNS de '{d}' NAO bate com a chave local da VPS!", "Re-sincronize o TXT default._domainkey com /etc/opendkim/keys/" + d + "/default.txt.")
        if not dmarc_v or not dmarc_policy:
            add_issue("ATENCAO", d, f"Registro DMARC (_dmarc.{d}) ausente ou sem politica valida (p=none/quarantine/reject).", "Publique TXT _dmarc com v=DMARC1; p=none; rua=mailto:contato@" + d)
        elif len(dmarc_recs) > 1:
            add_issue("ATENCAO", d, f"Existem {len(dmarc_recs)} registros DMARC em '_dmarc.{d}'.", "Mantenha apenas um registro TXT _dmarc.")
        if not postfix_dom_ok or not dovecot_dom_ok:
            add_issue("CRITICO", d, f"Dominio '{d}' ausente na configuracao local (Postfix virtual_domains: {'Sim' if postfix_dom_ok else 'Nao'}, Dovecot users: {'Sim' if dovecot_dom_ok else 'Nao'}).", "Reexecute o setup-mail-vps.sh para registrar o dominio.")
        if ptr_val and not ptr_dom_match:
            add_issue(
                "ATENCAO",
                f"PTR ({d})",
                f"PTR do IP ({server_ip}) aponta para '{ptr_val}', diferente de '{mh}'. Em multi-dominio no mesmo IP, envio direto por '{d}' pode perder reputacao por divergencia rDNS/HELO.",
                f"Para reputacao maxima em envio direto, use um IP dedicado com PTR={mh}, ou envie este dominio prioritariamente via relay (SMTP2GO/Resend)."
            )
        if not tls_ok:
            if tls_993["self_signed"] or tls_587["self_signed"]:
                add_issue("CRITICO", f"TLS ({mh})", f"'{mh}' usando certificado provisorio (self-signed). Clientes recusarao SSL.", "Clique em 'Rodar Certbot Multi-SAN (TLS)' em Controles Rapidos.")
            elif not (tls_993["covers_host"] and tls_587["covers_host"]):
                add_issue("CRITICO", f"TLS ({mh})", f"Certificado TLS atual ({tls_993['subject']}) NAO cobre '{mh}'!", "Clique em 'Rodar Certbot Multi-SAN (TLS)' em Controles Rapidos para gerar certificado multi-dominio SAN.")
            elif tls_993["days_left"] is not None and tls_993["days_left"] <= 14:
                add_issue("ATENCAO", f"TLS ({mh})", f"Certificado TLS de '{mh}' expira em {tls_993['days_left']} dia(s).", "Renove o certificado via Certbot.")

        if s2go_en and s2go_domains_map and not s2_info.get("verified"):
            add_issue("ATENCAO", f"SMTP2GO ({d})", f"Dominio '{d}' nao verificado no SMTP2GO (DKIM: {'OK' if s2_info.get('dkim_verified') else 'Pendente'}).", "Confira os CNAMEs do SMTP2GO no DNS e clique em 'Revalidar dominios'.")
        if resend_en and resend_domains_map and not rs_info.get("verified"):
            add_issue("ATENCAO", f"Resend ({d})", f"Dominio '{d}' pendente de verificacao no Resend (status: {rs_info.get('status') or 'ausente'}).", "Confira os registros DNS do Resend e clique em 'Revalidar dominios'.")

        all_ok = a_ok and mx_ok and spf_ok and dkim_ok and dmarc_ok and tls_ok and prov_ok and postfix_dom_ok and dovecot_dom_ok
        dns_domains.append({
            "domain": d,
            "mail_host": mh,
            "status": "OK" if all_ok else "ATENCAO",
            "a": {"ok": a_ok, "value": a_ip or "vazio"},
            "mx": {"ok": mx_ok, "value": mx_v or "vazio"},
            "spf": {
                "ok": spf_ok,
                "value": spf_v or "ausente",
                "count": len(spf_recs),
                "has_ip": spf_has_ip,
                "has_s2go": spf_has_s2go,
                "has_resend": spf_has_resend,
                "missing": spf_missing,
            },
            "dkim": {
                "ok": dkim_ok,
                "matches_local": dkim_matches_local,
                "priv_ok": local_dkim_priv,
                "in_tables": local_dkim_tables,
                "value": "alinhada" if dkim_matches_local else ("revogada" if dkim_revoked else ("divergente" if dkim_v and local_dkim_p else ("presente" if dkim_v else "ausente"))),
            },
            "dmarc": {
                "ok": dmarc_ok,
                "policy": dmarc_policy or "ausente",
                "has_rua": dmarc_has_rua,
                "value": f"p={dmarc_policy}" if dmarc_policy else ("invalido" if dmarc_v else "ausente"),
            },
            "ptr": {"ok": ptr_dom_match and fcrdns_ok, "value": ptr_val or "vazio", "matches_host": ptr_dom_match},
            "tls": {"ok": tls_ok, "covers_host": tls_993["covers_host"], "days_left": tls_993["days_left"]},
            "providers": {"ok": prov_ok, "summary": " | ".join(prov_notes) if prov_notes else "N/A"},
        })

    blacklists = check_dnsbl(server_ip)
    for bl in blacklists:
        if bl["listed"]:
            add_issue("CRITICO", f"RBL ({bl['name']})", f"IP {server_ip} listado na blacklist {bl['zone']} ({','.join(bl['codes'])}).", "Solicite delist no site da blacklist e revise conteudo/bounces.")

    metrics = get_system_metrics()
    if metrics["queue_count"] >= 20:
        add_issue("ATENCAO", "Fila Postfix", f"{metrics['queue_count']} e-mails retidos na fila do Postfix.", "Verifique logs de entrega ou clique em 'Forcar reenvio da fila'.")

    for sev, tgt, msg in scan_mail_log_anomalies():
        add_issue(sev, tgt, msg, "Confira os logs recentes na aba VPS & Relays.")

    mail_tail = read_mail_log_text(lines=25, units=("postfix", "dovecot", "opendkim"))
    _, warmup_tail = run_cmd(["journalctl", "-u", "mail-warmup@*", "-u", "mail-warmup-resend@*", "-n", "25", "--no-pager"], timeout=5)

    ms_transport_active = False
    if os.path.isfile("/etc/postfix/transport"):
        with open("/etc/postfix/transport", "r", encoding="utf-8", errors="replace") as f:
            ms_transport_active = ("hotmail.com" in f.read())

    sev_rank = {"CRITICO": 0, "ATENCAO": 1, "OK": 2}
    issues.sort(key=lambda x: sev_rank.get(x["severity"], 9))

    crit_count = sum(1 for x in issues if x["severity"] == "CRITICO")
    warn_count = sum(1 for x in issues if x["severity"] == "ATENCAO")

    if crit_count > 0:
        overall_status = "FALHA"
        overall_msg = f"{crit_count} problema(s) critico(s) e {warn_count} alerta(s) detectado(s). Veja o Diagnostico abaixo."
    elif warn_count > 0:
        overall_status = "ATENCAO"
        overall_msg = f"{warn_count} ponto(s) de atencao detectado(s) (incluindo alinhamento de PTR/DNS/TLS). Veja o Diagnostico abaixo."
    else:
        overall_status = "OK"
        overall_msg = "Operacao saudavel: VPS, FCrDNS/PTR, roteamento duplo, TLS, blacklists e DNS alinhados."

    return {
        "updated_at": datetime.datetime.now().strftime("%d/%m/%Y %H:%M:%S"),
        "overall": {"status": overall_status, "message": overall_msg, "crit_count": crit_count, "warn_count": warn_count},
        "server_ip": server_ip,
        "mail_host": mail_host,
        "postfix_myhostname": pf_myhost,
        "domains": domains,
        "ptr": {
            "ok": fcrdns_ok and helo_matches_ptr,
            "fcrdns_ok": fcrdns_ok,
            "helo_matches": helo_matches_ptr,
            "ptr_host": ptr_val or "nao configurado",
            "fwd_ip": ptr_fwd_ip or "nao resolvido",
            "value": f"{ptr_val or 'nao configurado'} -> {ptr_fwd_ip or 'N/A'}",
        },
        "blacklists": blacklists,
        "issues": issues,
        "ms_transport_active": ms_transport_active,
        "metrics": metrics,
        "services": services_status,
        "warmup_workers": warmup_workers,
        "ports": ports_status,
        "tls": tls_info,
        "tls_domains": tls_domains,
        "dns_domains": dns_domains,
        "relays": relays_status,
        "logs": {"mail": mail_tail, "warmup": warmup_tail},
        "settings_safe": {
            "primary_enabled": conf.get("PRIMARY_ENABLED", "no"),
            "primary_host": conf.get("PRIMARY_HOST", "mail.smtp2go.com"),
            "primary_port": conf.get("PRIMARY_PORT", "587"),
            "primary_smtp_user": conf.get("PRIMARY_SMTP_USER", ""),
            "backup_enabled": conf.get("BACKUP_ENABLED", "no"),
            "backup_host": conf.get("BACKUP_HOST", "smtp.resend.com"),
            "backup_port": conf.get("BACKUP_PORT", "587"),
        },
    }


def apply_postfix_transport_and_sasl(conf):
    prim_en = conf.get("PRIMARY_ENABLED") == "yes"
    back_en = conf.get("BACKUP_ENABLED") == "yes"
    p_host = (conf.get("PRIMARY_HOST") or "mail.smtp2go.com").strip()
    p_port = (conf.get("PRIMARY_PORT") or "587").strip()
    p_user = (conf.get("PRIMARY_SMTP_USER") or "").strip()
    p_pass = (conf.get("PRIMARY_SMTP_PASS") or "").strip()
    b_host = (conf.get("BACKUP_HOST") or "smtp.resend.com").strip()
    b_port = (conf.get("BACKUP_PORT") or "587").strip()
    b_user = (conf.get("BACKUP_SMTP_USER") or "resend").strip()
    b_pass = (conf.get("BACKUP_SMTP_PASS") or conf.get("BACKUP_API_KEY") or "").strip()

    sasl_lines = []
    if prim_en and p_user and p_pass:
        sasl_lines.append(f"[{p_host}]:{p_port} {p_user}:{p_pass}")
    if back_en and b_user and b_pass:
        sasl_lines.append(f"[{b_host}]:{b_port} {b_user}:{b_pass}")

    with open("/etc/postfix/sasl_passwd", "w", encoding="utf-8") as f:
        f.write("\n".join(sasl_lines) + ("\n" if sasl_lines else ""))
    os.chmod("/etc/postfix/sasl_passwd", 0o600)
    run_cmd(["postmap", "/etc/postfix/sasl_passwd"], timeout=6)
    if os.path.isfile("/etc/postfix/sasl_passwd.db"):
        os.chmod("/etc/postfix/sasl_passwd.db", 0o600)

    if sasl_lines:
        run_cmd(["postconf", "-e", "smtp_sasl_auth_enable = yes", "smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd", "smtp_sasl_security_options = noanonymous"], timeout=6)
    else:
        run_cmd(["postconf", "-e", "smtp_sasl_auth_enable = no"], timeout=6)

    ms_nexthop = ""
    if prim_en and p_user and p_pass:
        ms_nexthop = f"smtp:[{p_host}]:{p_port}"
        if back_en and b_pass:
            run_cmd(["postconf", "-e", f"smtp_fallback_relay = [{b_host}]:{b_port}"], timeout=6)
        else:
            run_cmd(["postconf", "-#", "smtp_fallback_relay"], timeout=6)
    elif back_en and b_pass:
        ms_nexthop = f"smtp:[{b_host}]:{b_port}"
        run_cmd(["postconf", "-#", "smtp_fallback_relay"], timeout=6)
    else:
        run_cmd(["postconf", "-#", "smtp_fallback_relay"], timeout=6)

    domains = get_domains(conf)
    t_lines = []
    if ms_nexthop:
        _, mydest_out = run_cmd(["postconf", "-h", "mydestination"], timeout=3)
        local_hosts = [h.strip() for h in mydest_out.replace(",", " ").split() if h.strip()]
        for d in domains:
            if d not in local_hosts:
                local_hosts.append(d)
            if f"mail.{d}" not in local_hosts:
                local_hosts.append(f"mail.{d}")
        for hdom in local_hosts:
            t_lines.append(f"{hdom} local:")
        for ms_dom in ("hotmail.com", "outlook.com", "live.com", "msn.com", "hotmail.com.br", "outlook.com.br"):
            t_lines.append(f"{ms_dom} {ms_nexthop}")
        with open("/etc/postfix/transport", "w", encoding="utf-8") as f:
            f.write("\n".join(t_lines) + "\n")
        run_cmd(["postmap", "/etc/postfix/transport"], timeout=6)
        run_cmd(["postconf", "-e", "transport_maps = hash:/etc/postfix/transport", "default_transport = smtp:"], timeout=6)
    else:
        with open("/etc/postfix/transport", "w", encoding="utf-8") as f:
            f.write("")
        run_cmd(["postmap", "/etc/postfix/transport"], timeout=6)
        run_cmd(["postconf", "-#", "transport_maps"], timeout=6)
        run_cmd(["postconf", "-e", "default_transport = smtp:"], timeout=6)
    for idx, d in enumerate(domains):
        p_cfg_path = f"/opt/mail-warmup/{d}/config.json"
        if os.path.isfile(p_cfg_path):
            try:
                with open(p_cfg_path, "r", encoding="utf-8") as f:
                    pc = json.load(f)
                pc["target_filter"] = "non_microsoft" if ms_nexthop else "all"
                with open(p_cfg_path, "w", encoding="utf-8") as f:
                    json.dump(pc, f, indent=2, ensure_ascii=False)
            except Exception:
                pass

        r_cfg_path = f"/opt/mail-warmup-resend/{d}/config.json"
        if os.path.isfile(r_cfg_path):
            try:
                with open(r_cfg_path, "r", encoding="utf-8") as f:
                    rc = json.load(f)
                has_s2 = (prim_en and bool(p_user and p_pass))
                has_rs = (back_en and bool(b_pass))
                if has_s2 and has_rs:
                    rc["enabled"] = True
                    if idx % 2 == 0:
                        rc["smtp_host"], rc["smtp_port"], rc["smtp_auth_user"], rc["smtp_auth_password"] = p_host, int(p_port or 587), p_user, p_pass
                    else:
                        rc["smtp_host"], rc["smtp_port"], rc["smtp_auth_user"], rc["smtp_auth_password"] = b_host, int(b_port or 587), b_user, b_pass
                elif has_s2:
                    rc["enabled"] = True
                    rc["smtp_host"], rc["smtp_port"], rc["smtp_auth_user"], rc["smtp_auth_password"] = p_host, int(p_port or 587), p_user, p_pass
                elif has_rs:
                    rc["enabled"] = True
                    rc["smtp_host"], rc["smtp_port"], rc["smtp_auth_user"], rc["smtp_auth_password"] = b_host, int(b_port or 587), b_user, b_pass
                else:
                    rc["enabled"] = False
                rc["target_filter"] = "microsoft_only"
                with open(r_cfg_path, "w", encoding="utf-8") as f:
                    json.dump(rc, f, indent=2, ensure_ascii=False)
            except Exception:
                pass

    run_cmd(["systemctl", "restart", "postfix"], timeout=10)
    run_cmd(["systemctl", "restart", "--no-block", "mail-warmup@*", "mail-warmup-resend@*"], timeout=10)


def execute_control_action(action, payload, conf):
    domains = get_domains(conf)
    if action == "restart_core":
        ok, out = run_cmd(["systemctl", "restart", "opendkim", "dovecot", "postfix", "fail2ban"], timeout=15)
        return {"ok": ok, "message": "Servicos de e-mail reiniciados." if ok else out}
    if action == "restart_warmup":
        for d in domains:
            rc_path = f"/opt/mail-warmup-resend/{d}/config.json"
            if os.path.isfile(rc_path):
                try:
                    rc = json.load(open(rc_path, "r", encoding="utf-8"))
                    if (rc.get("smtp_auth_password") or "").strip():
                        if rc.get("enabled") is False:
                            rc["enabled"] = True
                            json.dump(rc, open(rc_path, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
                        run_cmd(["systemctl", "enable", f"mail-warmup-resend@{d}.service"], timeout=6)
                except Exception:
                    pass
        ok, out = run_cmd(["systemctl", "restart", "mail-warmup@*", "mail-warmup-resend@*"], timeout=15)
        return {"ok": ok, "message": "Workers de warm-up reiniciados." if ok else out}
    if action == "flush_queue":
        ok, out = run_cmd(["postqueue", "-f"], timeout=10)
        return {"ok": ok, "message": "Fila do Postfix reenviada (postqueue -f)." if ok else out}
    if action == "clear_queue":
        ok, out = run_cmd(["postsuper", "-d", "ALL"], timeout=10)
        return {"ok": ok, "message": "Fila do Postfix limpa (postsuper -d ALL)." if ok else out}
    if action == "verify_providers":
        logs = []
        p_key = (conf.get("PRIMARY_API_KEY") or "").strip()
        b_key = (conf.get("BACKUP_API_KEY") or "").strip()
        for d in domains:
            if p_key:
                run_cmd([
                    "curl", "-sS", "-X", "POST", "https://api.smtp2go.com/v3/domain/verify",
                    "-H", "Content-Type: application/json",
                    "-H", f"X-Smtp2go-Api-Key: {p_key}",
                    "-d", json.dumps({"api_key": p_key, "domain": d})
                ], timeout=10)
                logs.append(f"SMTP2GO verify enviado para {d}")
            if conf.get("BACKUP_ENABLED") == "yes" and b_key:
                _, lst = run_cmd(["curl", "-sS", "-X", "GET", "https://api.resend.com/domains", "-H", f"Authorization: Bearer {b_key}"], timeout=10)
                try:
                    arr = json.loads(lst).get("data", [])
                    for it in arr:
                        if str(it.get("name", "")).lower() == d:
                            did = it.get("id")
                            if did:
                                run_cmd(["curl", "-sS", "-X", "POST", f"https://api.resend.com/domains/{did}/verify", "-H", f"Authorization: Bearer {b_key}"], timeout=10)
                                logs.append(f"Resend verify enviado para {d}")
                except Exception:
                    pass
            rc_path = f"/opt/mail-warmup-resend/{d}/config.json"
            if os.path.isfile(rc_path):
                try:
                    rc = json.load(open(rc_path, "r", encoding="utf-8"))
                    if (rc.get("smtp_auth_password") or "").strip() and rc.get("enabled") is False:
                        rc["enabled"] = True
                        json.dump(rc, open(rc_path, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
                        run_cmd(["systemctl", "enable", "--now", f"mail-warmup-resend@{d}.service"], timeout=8)
                except Exception:
                    pass
        return {"ok": True, "message": " | ".join(logs) if logs else "Nenhuma API key configurada."}
    if action == "renew_cert":
        server_ip = (conf.get("SERVER_IP") or "").strip()
        primary_dom = (conf.get("DOMAIN") or (domains[0] if domains else "")).strip().lower()
        if not primary_dom:
            return {"ok": False, "message": "Dominio nao informado."}
        primary_mh = f"mail.{primary_dom}"
        adm = f"contato@{primary_dom}"
        target_mhs = []
        for d in domains:
            mh = f"mail.{d}"
            a_vals = dig_records("A", mh)
            if not server_ip or server_ip in a_vals:
                target_mhs.append(mh)
        if not target_mhs:
            target_mhs = [primary_mh]
        cmd = [
            "certbot", "certonly", "--standalone", "--non-interactive",
            "--agree-tos", "--cert-name", primary_mh, "--expand", "-m", adm
        ]
        for mh in target_mhs:
            cmd.extend(["-d", mh])
        run_cmd(["systemctl", "stop", "postfix"], timeout=8)
        ok, out = run_cmd(cmd, timeout=60)
        run_cmd(["systemctl", "start", "postfix"], timeout=8)
        if ok:
            run_cmd(["systemctl", "restart", "dovecot", "postfix"], timeout=10)
        return {"ok": ok, "message": f"Certbot multi-SAN executado para {', '.join(target_mhs)}: {out[-300:]}"}
    if action == "update_limits":
        daily_cap = max(10, min(5000, int(payload.get("max_daily", 1000))))
        for d in domains:
            for base in ("/opt/mail-warmup", "/opt/mail-warmup-resend"):
                cpath = f"{base}/{d}/config.json"
                if os.path.isfile(cpath):
                    try:
                        with open(cpath, "r", encoding="utf-8") as f:
                            c = json.load(f)
                        c["max_daily_after_day10"] = daily_cap
                        c["consecutive_errors"] = 0
                        with open(cpath, "w", encoding="utf-8") as f:
                            json.dump(c, f, indent=2, ensure_ascii=False)
                    except Exception:
                        pass
                spath = f"{base}/{d}/state.json"
                if os.path.isfile(spath):
                    try:
                        with open(spath, "r", encoding="utf-8") as f:
                            st = json.load(f)
                        st["consecutive_errors"] = 0
                        with open(spath, "w", encoding="utf-8") as f:
                            json.dump(st, f, indent=2, ensure_ascii=False)
                    except Exception:
                        pass
        run_cmd(["systemctl", "restart", "--no-block", "mail-warmup@*", "mail-warmup-resend@*"], timeout=10)
        return {"ok": True, "message": f"Limite diario ajustado para {daily_cap} e erros zerados."}
    if action == "update_relays":
        updates = {}
        if "primary_enabled" in payload:
            updates["PRIMARY_ENABLED"] = "yes" if payload["primary_enabled"] in ("yes", True, "true", "1") else "no"
        if payload.get("primary_host"):
            updates["PRIMARY_HOST"] = str(payload["primary_host"]).strip()
        if payload.get("primary_port"):
            updates["PRIMARY_PORT"] = str(payload["primary_port"]).strip()
        if "primary_smtp_user" in payload:
            updates["PRIMARY_SMTP_USER"] = str(payload["primary_smtp_user"]).strip()
        if (payload.get("primary_smtp_pass") or "").strip():
            updates["PRIMARY_SMTP_PASS"] = str(payload["primary_smtp_pass"]).strip()
        if (payload.get("primary_api_key") or "").strip():
            updates["PRIMARY_API_KEY"] = str(payload["primary_api_key"]).strip()

        if "backup_enabled" in payload:
            updates["BACKUP_ENABLED"] = "yes" if payload["backup_enabled"] in ("yes", True, "true", "1") else "no"
        if payload.get("backup_host"):
            updates["BACKUP_HOST"] = str(payload["backup_host"]).strip()
        if payload.get("backup_port"):
            updates["BACKUP_PORT"] = str(payload["backup_port"]).strip()
        if (payload.get("backup_api_key") or "").strip():
            bkey = str(payload["backup_api_key"]).strip()
            updates["BACKUP_API_KEY"] = bkey
            updates["BACKUP_SMTP_USER"] = "resend"
            updates["BACKUP_SMTP_PASS"] = bkey

        new_conf = save_conf(updates)
        apply_postfix_transport_and_sasl(new_conf)
        return {"ok": True, "message": "Configuracao de relays e roteamento Microsoft/VPS aplicada."}

    return {"ok": False, "message": "Acao desconhecida."}


HTML_PAGE = r"""<!doctype html>
<html lang="pt-BR">
<head>
  <meta charset="utf-8">
  <title>Monitor & Controle — VPS Mail + Relays</title>
  <style>
    * { box-sizing: border-box; }
    body { font-family: Arial, sans-serif; background: #0f1115; color: #e6e8ec; margin: 0; padding: 20px; }
    .top { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 12px; margin-bottom: 16px; }
    h1 { margin: 0; font-size: 21px; }
    .sub { color: #9aa2b1; font-size: 12px; margin-top: 3px; }
    .tabs { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 18px; border-bottom: 1px solid #242934; padding-bottom: 10px; }
    .tab-btn { background: #181b22; color: #cbd2df; border: 1px solid #282e3b; border-radius: 7px; padding: 9px 14px; cursor: pointer; font-size: 13px; font-weight: bold; }
    .tab-btn.active { background: #2563eb; color: #fff; border-color: #3b82f6; }
    .tab-panel { display: none; }
    .tab-panel.active { display: block; }
    .banner { padding: 12px 16px; border-radius: 8px; margin-bottom: 16px; font-weight: bold; font-size: 13px; border: 1px solid transparent; }
    .banner.OK { background: #112b1d; color: #4ade80; border-color: #1f5135; }
    .banner.ATENCAO { background: #2f240e; color: #facc15; border-color: #634914; }
    .banner.FALHA { background: #361418; color: #f87171; border-color: #6e222a; }
    .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(175px, 1fr)); gap: 12px; margin-bottom: 18px; }
    .card { background: #181b22; border: 1px solid #262b36; border-radius: 8px; padding: 13px 15px; }
    .card .lbl { font-size: 11px; color: #9aa2b1; text-transform: uppercase; }
    .card .val { font-size: 20px; font-weight: bold; margin-top: 4px; }
    .section { background: #181b22; border: 1px solid #262b36; border-radius: 8px; padding: 15px; margin-bottom: 16px; overflow-x: auto; }
    .section h2 { margin: 0 0 12px; font-size: 15px; }
    .chips { display: flex; flex-wrap: wrap; gap: 8px; }
    .chip { background: #12151b; border: 1px solid #262c38; border-radius: 6px; padding: 7px 11px; font-size: 12px; display: flex; align-items: center; gap: 7px; }
    .badge { padding: 2px 8px; border-radius: 999px; font-size: 11px; font-weight: bold; display: inline-block; }
    .OK, .Delivered, .LIMPO { background: #143824; color: #4ade80; }
    .ATENCAO, .Deferred, .PAUSADO, .SEM { background: #3b2f13; color: #facc15; }
    .FALHA, .CRITICO, .Bounced, .FECHADA, .ERRO, .LISTADO { background: #42191c; color: #f87171; }
    .DESATIVADO { background: #252a34; color: #9aa2b1; }
    table { width: 100%; border-collapse: collapse; background: #181b22; border-radius: 8px; overflow: hidden; font-size: 12px; }
    th, td { text-align: left; padding: 9px 11px; border-bottom: 1px solid #242934; vertical-align: top; }
    th { background: #20242e; color: #cbd2df; }
    .btn { background: #2563eb; color: #fff; border: none; border-radius: 6px; padding: 8px 13px; cursor: pointer; font-size: 12px; font-weight: bold; }
    .btn:hover { opacity: 0.92; }
    .btn.sec { background: #2b313e; }
    .btn.warn { background: #b83227; }
    .btn.ok { background: #15803d; }
    .toolbar { display: flex; gap: 8px; flex-wrap: wrap; align-items: center; margin-bottom: 12px; }
    textarea, input, select { background: #11141a; color: #e6e8ec; border: 1px solid #2b313e; border-radius: 6px; padding: 8px; font-size: 12px; }
    textarea { width: 100%; height: 70px; }
    .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 10px; margin-bottom: 12px; }
    .form-grid label { display: block; font-size: 11px; color: #9aa2b1; margin-bottom: 4px; }
    .form-grid input, .form-grid select { width: 100%; }
    pre { background: #101318; border: 1px solid #222732; border-radius: 6px; padding: 10px; font-size: 11px; color: #cbd5e1; overflow-x: auto; max-height: 240px; white-space: pre-wrap; }
    .msg { margin-top: 8px; color: #4ade80; font-size: 12px; min-height: 18px; }
  </style>
</head>
<body>
  <div class="top">
    <div>
      <h1>Monitor & Controle — VPS Mail + Relays</h1>
      <div class="sub" id="metaSub">Carregando status da operacao...</div>
    </div>
    <div class="toolbar" style="margin:0;">
      <button class="btn sec" id="btnRefresh" type="button">Atualizar agora</button>
    </div>
  </div>

  <div class="tabs">
    <button class="tab-btn active" data-tab="overview" type="button">1. Visao Geral</button>
    <button class="tab-btn" data-tab="deliveries" type="button">2. Envios VPS & Bounces</button>
    <button class="tab-btn" data-tab="infra" type="button">3. VPS & Relays</button>
    <button class="tab-btn" data-tab="controls" type="button">4. Controles Rapidos</button>
  </div>

  <div id="banner" class="banner OK">Verificando operacao...</div>

  <div id="tab-overview" class="tab-panel active">
    <div class="grid" id="ov-kpis"></div>
    <div class="section">
      <h2>Diagnostico de Problemas & Alertas da Operacao</h2>
      <table>
        <thead>
          <tr><th>Severidade</th><th>Alvo</th><th>Problema Detectado</th><th>Acao Recomendada</th></tr>
        </thead>
        <tbody id="ov-issues"></tbody>
      </table>
    </div>
    <div class="section">
      <h2>Servicos & Portas</h2>
      <div class="chips" id="ov-services"></div>
    </div>
    <div class="section">
      <h2>Warm-up Duplo (VPS Direto vs. Relay Microsoft)</h2>
      <table>
        <thead>
          <tr><th>Dominio</th><th>Worker</th><th>Rota</th><th>Status</th><th>Enviados hoje</th><th>Erros seguidos</th><th>Seeds ativos</th></tr>
        </thead>
        <tbody id="ov-workers"></tbody>
      </table>
    </div>
    <div class="section">
      <h2>DNS, PTR, TLS & Provedores por Dominio</h2>
      <table>
        <thead>
          <tr><th>Dominio</th><th>Status</th><th>A (mail)</th><th>MX</th><th>SPF</th><th>DKIM</th><th>DMARC</th><th>PTR / Reverso</th><th>TLS</th><th>Relays</th></tr>
        </thead>
        <tbody id="ov-dns"></tbody>
      </table>
    </div>
  </div>

  <div id="tab-deliveries" class="tab-panel">
    <div class="grid" id="del-kpis"></div>
    <div class="section">
      <h2>Limpeza de E-mails Quicados (Bounces)</h2>
      <div class="toolbar">
        <button class="btn warn" id="btnCleanDetected" type="button">Remover bounces detectados da base</button>
        <button class="btn sec" id="btnDisableDetected" type="button">Apenas desativar bounces detectados</button>
      </div>
      <div style="font-size:12px;color:#9aa2b1;margin-bottom:6px;">Colar e-mails quicados extras (separados por linha, virgula ou ponto e virgula):</div>
      <textarea id="extraBounces" placeholder="exemplo1@gmail.com&#10;exemplo2@hotmail.com"></textarea>
      <div class="toolbar" style="margin-top:8px;">
        <button class="btn warn" id="btnRemoveManual" type="button">Remover lista colada da base</button>
        <button class="btn" id="btnDisableManual" type="button">Apenas desativar lista colada</button>
      </div>
      <div class="msg" id="bounceFeedback"></div>
    </div>
    <div class="section">
      <h2>Historico de Envios (VPS Direto & Relays)</h2>
      <table>
        <thead>
          <tr><th>Data/Hora</th><th>Para</th><th>Via</th><th>Status</th><th>Detalhe</th></tr>
        </thead>
        <tbody id="del-rows"></tbody>
      </table>
    </div>
  </div>

  <div id="tab-infra" class="tab-panel">
    <div class="grid" id="inf-metrics"></div>
    <div class="section">
      <h2>Reputacao de IP (FCrDNS / PTR & Blacklists)</h2>
      <div id="inf-reputation" style="font-size:12px;line-height:1.7;margin-bottom:10px;"></div>
      <div class="chips" id="inf-rbl"></div>
    </div>
    <div class="section">
      <h2>Certificados TLS por Dominio (Multi-SAN / Portas 993, 587 e 465)</h2>
      <div id="inf-tls" style="font-size:12px;line-height:1.7;"></div>
    </div>
    <div class="section">
      <h2>Relays (SMTP2GO & Resend)</h2>
      <table>
        <thead>
          <tr><th>Provedor</th><th>Ativo</th><th>Endpoint</th><th>Usuario</th><th>TCP</th><th>API</th><th>Status</th></tr>
        </thead>
        <tbody id="inf-relays"></tbody>
      </table>
    </div>
    <div class="section">
      <h2>Logs Recentes — Postfix / Dovecot / OpenDKIM</h2>
      <pre id="inf-log-mail"></pre>
    </div>
    <div class="section">
      <h2>Logs Recentes — Warm-up</h2>
      <pre id="inf-log-warmup"></pre>
    </div>
  </div>

  <div id="tab-controls" class="tab-panel">
    <div class="section">
      <h2>Acoes Imediatas (Sem Terminal)</h2>
      <div class="toolbar">
        <button class="btn" id="btnRestartCore" type="button">Reiniciar Postfix/Dovecot/DKIM</button>
        <button class="btn" id="btnRestartWarmup" type="button">Reiniciar Warm-up</button>
        <button class="btn ok" id="btnFlushQueue" type="button">Forcar reenvio da fila</button>
        <button class="btn warn" id="btnClearQueue" type="button">Limpar fila travada</button>
        <button class="btn sec" id="btnVerifyProviders" type="button">Revalidar dominios (SMTP2GO/Resend)</button>
        <button class="btn sec" id="btnRenewCert" type="button">Rodar Certbot Multi-SAN (TLS)</button>
      </div>
      <div class="toolbar" style="margin-top:10px;">
        <label style="font-size:12px;">Limite diario warm-up (apos dia 10):
          <input type="number" id="ctrlMaxDaily" value="1000" min="10" max="5000" style="width:90px;margin-left:6px;">
        </label>
        <button class="btn" id="btnSaveLimits" type="button">Aplicar limite e zerar erros</button>
      </div>
      <div class="msg" id="ctrlFeedback"></div>
    </div>

    <div class="section">
      <h2>Configuracao de Relays & Roteamento (Microsoft -> Relays | Demais -> VPS Direto)</h2>
      <div class="form-grid">
        <div>
          <label>SMTP2GO Ativo</label>
          <select id="cfgPrimEn"><option value="yes">Sim</option><option value="no">Nao</option></select>
        </div>
        <div>
          <label>SMTP2GO Host</label>
          <input type="text" id="cfgPrimHost" placeholder="mail.smtp2go.com">
        </div>
        <div>
          <label>SMTP2GO Porta</label>
          <input type="text" id="cfgPrimPort" placeholder="587">
        </div>
        <div>
          <label>SMTP2GO SMTP User</label>
          <input type="text" id="cfgPrimUser" placeholder="usuario_smtp">
        </div>
        <div>
          <label>SMTP2GO SMTP Password (vazio = manter)</label>
          <input type="password" id="cfgPrimPass" placeholder="********">
        </div>
        <div>
          <label>SMTP2GO API Key (vazio = manter)</label>
          <input type="password" id="cfgPrimApi" placeholder="api-...">
        </div>
        <div>
          <label>Resend Ativo</label>
          <select id="cfgBackEn"><option value="yes">Sim</option><option value="no">Nao</option></select>
        </div>
        <div>
          <label>Resend API Key (vazio = manter)</label>
          <input type="password" id="cfgBackApi" placeholder="re_...">
        </div>
      </div>
      <button class="btn ok" id="btnSaveRelays" type="button">Salvar e aplicar no Postfix / Warm-up</button>
      <div class="msg" id="relayFeedback"></div>
    </div>
  </div>

  <script>
    let latestOverview = null;
    let formInitialized = false;

    function openTab(name) {
      document.querySelectorAll('.tab-btn').forEach(b => b.classList.toggle('active', b.dataset.tab === name));
      document.querySelectorAll('.tab-panel').forEach(p => p.classList.toggle('active', p.id === 'tab-' + name));
    }

    document.querySelectorAll('.tab-btn').forEach(btn => {
      btn.addEventListener('click', () => openTab(btn.dataset.tab));
    });

    function esc(s) {
      return String(s == null ? '' : s)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;');
    }

    function bdg(okOrStatus) {
      if (okOrStatus === true || okOrStatus === 'OK' || okOrStatus === 'Delivered' || okOrStatus === 'LIMPO') {
        return `<span class="badge OK">${okOrStatus === true ? 'OK' : okOrStatus}</span>`;
      }
      if (okOrStatus === 'ATENCAO' || okOrStatus === 'Deferred' || okOrStatus === 'PAUSADO' || okOrStatus === 'SEM CHAVE') {
        return `<span class="badge ATENCAO">${okOrStatus}</span>`;
      }
      if (okOrStatus === 'DESATIVADO') {
        return `<span class="badge DESATIVADO">DESATIVADO</span>`;
      }
      return `<span class="badge FALHA">${okOrStatus === false ? 'FALHA' : okOrStatus}</span>`;
    }

    async function refreshAll(manual = false) {
      const btn = document.getElementById('btnRefresh');
      if (manual && btn) btn.innerText = 'Atualizando...';
      try {
        const r = await fetch('/api/overview?ts=' + Date.now(), {
          cache: 'no-store',
          headers: {'Cache-Control': 'no-cache'}
        });
        const d = await r.json();
        latestOverview = d;
        const st = d.status;

        document.getElementById('metaSub').innerText =
          `IP: ${st.server_ip || '-'} | Host: ${st.mail_host || '-'} | PTR: ${st.ptr.value} | Rota MS: ${st.ms_transport_active ? 'Relay ativo' : 'Direto/Padrao'} | Atualizado: ${st.updated_at || '-'}`;

        const ban = document.getElementById('banner');
        ban.className = `banner ${st.overall.status}`;
        ban.innerText = `[${st.overall.status}] ${st.overall.message} (${st.updated_at || ''})`;

        document.getElementById('ov-kpis').innerHTML = `
          <div class="card"><div class="lbl">Dominios ativos</div><div class="val">${st.domains.length}</div></div>
          <div class="card"><div class="lbl">Alertas / Criticos</div><div class="val">${st.overall.crit_count || 0} crit / ${st.overall.warn_count || 0} aler</div></div>
          <div class="card"><div class="lbl">Fila Postfix</div><div class="val">${st.metrics.queue_count}</div></div>
          <div class="card"><div class="lbl">Bounces detectados</div><div class="val">${d.bounces.bounced_count}</div></div>
          <div class="card"><div class="lbl">Seeds ativos</div><div class="val">${d.bounces.active_seeds}</div></div>
        `;

        const iss = st.issues || [];
        document.getElementById('ov-issues').innerHTML = iss.length
          ? iss.map(i => `
              <tr>
                <td>${bdg(i.severity)}</td>
                <td><b>${esc(i.target)}</b></td>
                <td>${esc(i.title)}</td>
                <td style="color:#cbd5e1">${esc(i.action)}</td>
              </tr>
            `).join('')
          : `<tr><td colspan="4">${bdg('OK')} Nenhum problema operacional ou de reputacao detectado.</td></tr>`;

        const svcChips = st.services.map(s => `<div class="chip"><b>${esc(s.name)}</b> ${bdg(s.status)}</div>`);
        const portChips = st.ports.map(p => `<div class="chip"><b>TCP ${p.port}</b> ${bdg(p.status)}</div>`);
        document.getElementById('ov-services').innerHTML = svcChips.concat(portChips).join('');

        document.getElementById('ov-workers').innerHTML = st.warmup_workers.map(w => `
          <tr>
            <td>${esc(w.domain)}</td>
            <td>${esc(w.worker)}</td>
            <td>${esc(w.mode)}</td>
            <td>${bdg(w.status)}</td>
            <td>${w.sent_today}</td>
            <td>${w.errors}</td>
            <td>${w.seeds_active}</td>
          </tr>
        `).join('');

        document.getElementById('ov-dns').innerHTML = st.dns_domains.map(dd => {
          const spfSub = dd.spf.count > 1
            ? `${dd.spf.count} SPFs!`
            : (dd.spf.missing && dd.spf.missing.length
              ? `falta: ${dd.spf.missing.join(', ')}`
              : `IP:${dd.spf.has_ip ? 'OK' : 'Nao'} S2GO:${dd.spf.has_s2go ? 'OK' : 'Nao'} Resend:${dd.spf.has_resend ? 'OK' : 'Nao'}`);
          const dkimSub = `${dd.dkim.value} (priv:${dd.dkim.priv_ok ? 'OK' : 'Nao'})`;
          const dmarcSub = `${dd.dmarc.value}${dd.dmarc.has_rua ? ' rua:OK' : ''}`;
          return `
          <tr>
            <td><b>${esc(dd.domain)}</b></td>
            <td>${bdg(dd.status)}</td>
            <td>${bdg(dd.a.ok)} <span style="color:#9aa2b1">${esc(dd.a.value)}</span></td>
            <td>${bdg(dd.mx.ok)} <span style="color:#9aa2b1">${esc(dd.mx.value)}</span></td>
            <td>${bdg(dd.spf.ok)} <div style="color:#9aa2b1;font-size:11px;margin-top:2px;">${esc(spfSub)}</div></td>
            <td>${bdg(dd.dkim.ok)} <div style="color:#9aa2b1;font-size:11px;margin-top:2px;">${esc(dkimSub)}</div></td>
            <td>${bdg(dd.dmarc.ok)} <div style="color:#9aa2b1;font-size:11px;margin-top:2px;">${esc(dmarcSub)}</div></td>
            <td>${dd.ptr.matches_host ? bdg(true) : bdg('ATENCAO')} <div style="color:#9aa2b1;font-size:11px;margin-top:2px;">${esc(dd.ptr.value)}</div></td>
            <td>${bdg(dd.tls.ok)} <span style="color:#9aa2b1">${dd.tls.days_left !== null && dd.tls.days_left !== undefined ? dd.tls.days_left + 'd' : ''}</span></td>
            <td>${bdg(dd.providers.ok)} <div style="color:#9aa2b1;font-size:11px;margin-top:2px;">${esc(dd.providers.summary)}</div></td>
          </tr>`;
        }).join('');

        document.getElementById('del-kpis').innerHTML = `
          <div class="card"><div class="lbl">Envios listados</div><div class="val">${d.deliveries.length}</div></div>
          <div class="card"><div class="lbl">Bounces detectados</div><div class="val">${d.bounces.bounced_count}</div></div>
          <div class="card"><div class="lbl">Seeds ativos</div><div class="val">${d.bounces.active_seeds}</div></div>
          <div class="card"><div class="lbl">Seeds desativados</div><div class="val">${d.bounces.disabled_seeds}</div></div>
        `;

        document.getElementById('del-rows').innerHTML = d.deliveries.map(ev => `
          <tr>
            <td>${ev.ts}</td>
            <td>${ev.to}</td>
            <td>${ev.via}</td>
            <td>${bdg(ev.status)}</td>
            <td>${ev.detail || ev.relay}</td>
          </tr>
        `).join('');

        document.getElementById('inf-metrics').innerHTML = `
          <div class="card"><div class="lbl">Load (1m/5m/15m)</div><div class="val">${st.metrics.load}</div></div>
          <div class="card"><div class="lbl">Memoria usada</div><div class="val">${st.metrics.mem_pct}</div></div>
          <div class="card"><div class="lbl">Disco usado / Livre</div><div class="val">${st.metrics.disk_pct} <span style="font-size:13px;color:#9aa2b1">(${st.metrics.disk_free})</span></div></div>
          <div class="card"><div class="lbl">Uptime</div><div class="val" style="font-size:15px;">${st.metrics.uptime}</div></div>
        `;

        document.getElementById('inf-reputation').innerHTML = `
          <div><b>IP VPS:</b> ${st.server_ip || '-'} | <b>Postfix myhostname:</b> ${st.postfix_myhostname || '-'}</div>
          <div><b>PTR / FCrDNS:</b> ${bdg(st.ptr.fcrdns_ok)} ${st.ptr.value} | <b>HELO == PTR:</b> ${bdg(st.ptr.helo_matches)}</div>
        `;
        document.getElementById('inf-rbl').innerHTML = (st.blacklists || []).map(b =>
          `<div class="chip"><b>${b.name}</b> ${bdg(b.status)}</div>`
        ).join('');

        const tlsRows = (st.tls_domains || []).map(td =>
          `<div><b>${td.mail_host}:</b> ${bdg(td.ok)} ${td.subject} ${td.days_left !== null && td.days_left !== undefined ? '(expira em ' + td.days_left + ' dias)' : ''}</div>`
        ).join('');
        document.getElementById('inf-tls').innerHTML = tlsRows + `
          <div style="margin-top:8px;color:#9aa2b1;"><b>Banner Portas (${st.tls.host}):</b> 993: ${st.tls.port_993} | 587: ${st.tls.port_587} | 465: ${st.tls.port_465}</div>
        `;

        document.getElementById('inf-relays').innerHTML = st.relays.map(rl => `
          <tr>
            <td><b>${rl.name}</b></td>
            <td>${rl.enabled ? 'Sim' : 'Nao'}</td>
            <td>${rl.host}</td>
            <td>${rl.user}</td>
            <td>${bdg(rl.tcp_ok)}</td>
            <td>${bdg(rl.api_label || rl.api_ok)} <span style="color:#9aa2b1;font-size:11px;">${rl.api_detail || ''}</span></td>
            <td>${bdg(rl.status)}</td>
          </tr>
        `).join('');

        document.getElementById('inf-log-mail').innerText = st.logs.mail || 'Sem logs recentes.';
        document.getElementById('inf-log-warmup').innerText = st.logs.warmup || 'Sem logs recentes.';

        if (!formInitialized && st.settings_safe) {
          document.getElementById('cfgPrimEn').value = st.settings_safe.primary_enabled || 'no';
          document.getElementById('cfgPrimHost').value = st.settings_safe.primary_host || 'mail.smtp2go.com';
          document.getElementById('cfgPrimPort').value = st.settings_safe.primary_port || '587';
          document.getElementById('cfgPrimUser').value = st.settings_safe.primary_smtp_user || '';
          document.getElementById('cfgBackEn').value = st.settings_safe.backup_enabled || 'no';
          formInitialized = true;
        }
      } catch (err) {
        const ban = document.getElementById('banner');
        ban.className = 'banner FALHA';
        ban.innerText = 'Erro ao consultar /api/overview: ' + err;
      } finally {
        if (btn) btn.innerText = 'Atualizar agora';
      }
    }

    async function postClean(emails, deleteCompletely) {
      const r = await fetch('/api/clean-bounces?ts=' + Date.now(), {
        method: 'POST',
        cache: 'no-store',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({emails, delete_completely: deleteCompletely})
      });
      const res = await r.json();
      document.getElementById('bounceFeedback').innerText =
        res.message || `Concluido: ${res.affected_items || 0} registro(s) alterado(s) em ${res.files_updated || 0} arquivo(s).`;
      await refreshAll(true);
    }

    async function runAction(action, extra = {}) {
      const r = await fetch('/api/control?ts=' + Date.now(), {
        method: 'POST',
        cache: 'no-store',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({action, ...extra})
      });
      const res = await r.json();
      document.getElementById('ctrlFeedback').innerText = res.message || 'Executado.';
      await refreshAll(true);
    }

    document.getElementById('btnRefresh').addEventListener('click', () => refreshAll(true));
    document.getElementById('btnCleanDetected').addEventListener('click', async () => {
      await refreshAll(false);
      await postClean((latestOverview && latestOverview.bounces && latestOverview.bounces.bounced_emails) || [], true);
    });
    document.getElementById('btnDisableDetected').addEventListener('click', async () => {
      await refreshAll(false);
      await postClean((latestOverview && latestOverview.bounces && latestOverview.bounces.bounced_emails) || [], false);
    });
    document.getElementById('btnRemoveManual').addEventListener('click', async () => {
      const raw = document.getElementById('extraBounces').value || '';
      const list = raw.split(/[\n,;]+/).map(s => s.trim().toLowerCase()).filter(s => s.includes('@'));
      await postClean(list, true);
    });
    document.getElementById('btnDisableManual').addEventListener('click', async () => {
      const raw = document.getElementById('extraBounces').value || '';
      const list = raw.split(/[\n,;]+/).map(s => s.trim().toLowerCase()).filter(s => s.includes('@'));
      await postClean(list, false);
    });

    document.getElementById('btnRestartCore').addEventListener('click', () => runAction('restart_core'));
    document.getElementById('btnRestartWarmup').addEventListener('click', () => runAction('restart_warmup'));
    document.getElementById('btnFlushQueue').addEventListener('click', () => runAction('flush_queue'));
    document.getElementById('btnClearQueue').addEventListener('click', () => runAction('clear_queue'));
    document.getElementById('btnVerifyProviders').addEventListener('click', () => runAction('verify_providers'));
    document.getElementById('btnRenewCert').addEventListener('click', () => runAction('renew_cert'));
    document.getElementById('btnSaveLimits').addEventListener('click', () => {
      const val = parseInt(document.getElementById('ctrlMaxDaily').value || '1000', 10);
      runAction('update_limits', {max_daily: val});
    });
    document.getElementById('btnSaveRelays').addEventListener('click', async () => {
      const payload = {
        action: 'update_relays',
        primary_enabled: document.getElementById('cfgPrimEn').value,
        primary_host: document.getElementById('cfgPrimHost').value,
        primary_port: document.getElementById('cfgPrimPort').value,
        primary_smtp_user: document.getElementById('cfgPrimUser').value,
        primary_smtp_pass: document.getElementById('cfgPrimPass').value,
        primary_api_key: document.getElementById('cfgPrimApi').value,
        backup_enabled: document.getElementById('cfgBackEn').value,
        backup_api_key: document.getElementById('cfgBackApi').value,
      };
      const r = await fetch('/api/control?ts=' + Date.now(), {
        method: 'POST',
        cache: 'no-store',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify(payload)
      });
      const res = await r.json();
      document.getElementById('relayFeedback').innerText = res.message || 'Salvo.';
      document.getElementById('cfgPrimPass').value = '';
      document.getElementById('cfgPrimApi').value = '';
      document.getElementById('cfgBackApi').value = '';
      await refreshAll(true);
    });

    refreshAll(false);
    setInterval(() => refreshAll(false), 20000);
  </script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def check_auth(self):
        conf = load_conf()
        expected = base64.b64encode(f"{conf['PANEL_USER']}:{conf['PANEL_PASS']}".encode()).decode()
        auth = self.headers.get("Authorization", "")
        if auth == f"Basic {expected}":
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="VPS Mail Monitor"')
        self.end_headers()
        return False

    def send_json(self, code, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Pragma", "no-cache")
        self.send_header("Expires", "0")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_HEAD(self):
        if not self.check_auth():
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()

    def do_GET(self):
        if not self.check_auth():
            return
        path = urlparse(self.path).path
        conf = load_conf()
        domains = get_domains(conf)
        if path == "/api/overview":
            payload = {
                "status": get_full_status(conf),
                "deliveries": parse_postfix_deliveries(300, domains=domains),
                "bounces": get_bounced_and_seed_stats(domains=domains),
            }
            self.send_json(200, payload)
            return

        raw = HTML_PAGE.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        if not self.check_auth():
            return
        path = urlparse(self.path).path
        length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else "{}"
        try:
            data = json.loads(body)
        except Exception:
            data = {}
        conf = load_conf()

        if path == "/api/clean-bounces":
            res = clean_bounced_emails(
                data.get("emails", []),
                bool(data.get("delete_completely", True)),
            )
            self.send_json(200, res)
            return

        if path == "/api/control":
            res = execute_control_action(str(data.get("action") or ""), data, conf)
            self.send_json(200, res)
            return

        self.send_json(404, {"ok": False, "message": "Rota nao encontrada."})


def main():
    conf = load_conf()
    port = int(conf.get("PANEL_PORT", "8088") or "8088")
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    server.serve_forever()


if __name__ == "__main__":
    main()
PANELPY
chmod 750 /opt/mail-dashboard/server.py

cat <<'PANELSVC' > /etc/systemd/system/mail-dashboard.service
[Unit]
Description=VPS Mail & Warm-up Web Dashboard
After=network-online.target postfix.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/mail-dashboard
ExecStart=/usr/bin/python3 /opt/mail-dashboard/server.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
PANELSVC

systemctl daemon-reload
systemctl disable mail-warmup.service 2>/dev/null || true
systemctl stop mail-warmup.service 2>/dev/null || true

postfix check || true
doveconf -n >/dev/null || true
newaliases || true
systemctl enable opendkim dovecot postfix fail2ban mail-dashboard || true
systemctl restart opendkim dovecot fail2ban || true
systemctl reload postfix 2>/dev/null || systemctl restart postfix || true
systemctl restart mail-dashboard.service || true

for d in "${DOMAINS[@]}"; do
  systemctl enable "mail-warmup@${d}.service" || true
  systemctl restart "mail-warmup@${d}.service" || true

  relay_on="$(python3 -c "import json; print(json.load(open('/opt/mail-warmup-resend/${d}/config.json')).get('enabled', False))" 2>/dev/null || echo "False")"
  if [[ "$relay_on" == "True" ]]; then
    systemctl enable "mail-warmup-resend@${d}.service" || true
    systemctl restart "mail-warmup-resend@${d}.service" || true
  else
    systemctl disable "mail-warmup-resend@${d}.service" 2>/dev/null || true
    systemctl stop "mail-warmup-resend@${d}.service" 2>/dev/null || true
  fi

  if [[ -n "$PRIMARY_API_KEY" ]]; then
    curl -sS -X POST "https://api.smtp2go.com/v3/domain/verify" \
      -H "Content-Type: application/json" \
      -H "X-Smtp2go-Api-Key: ${PRIMARY_API_KEY}" \
      -d "{\"api_key\":\"${PRIMARY_API_KEY}\",\"domain\":\"${d}\"}" >/dev/null 2>&1 || true
  fi
  rd_id="${RESEND_IDS[$d]:-}"
  if [[ "$BACKUP_ENABLED" == "yes" && -n "$BACKUP_API_KEY" && -n "$rd_id" ]]; then
    curl -sS -X POST "https://api.resend.com/domains/${rd_id}/verify" \
      -H "Authorization: Bearer ${BACKUP_API_KEY}" >/dev/null 2>&1 || true
  fi
done

VERIFY_FAILS=0
run_final_verification() {
  echo
  echo "============================================================"
  echo "  [8/8] VERIFICACAO FINAL DE SAUDE E ENTREGA"
  echo "============================================================"

  local svc
  for svc in postfix dovecot opendkim fail2ban mail-dashboard; do
    if systemctl is-active --quiet "$svc"; then
      echo "  [OK] Servico ativo: $svc"
    else
      echo "  [FALHA] Servico inativo: $svc"
      VERIFY_FAILS=$((VERIFY_FAILS + 1))
    fi
  done

  local d lbl relay_on
  for d in "${DOMAINS[@]}"; do
    lbl="${DOMAIN_LABELS[$d]}"
    if systemctl is-active --quiet "mail-warmup@${d}.service"; then
      echo "  [OK] [${lbl}] Warm-up VPS direto ativo: mail-warmup@${d}"
    else
      echo "  [FALHA] [${lbl}] Warm-up VPS direto inativo: mail-warmup@${d}"
      VERIFY_FAILS=$((VERIFY_FAILS + 1))
    fi
    relay_on="$(python3 -c "import json; print(json.load(open('/opt/mail-warmup-resend/${d}/config.json')).get('enabled', False))" 2>/dev/null || echo "False")"
    if [[ "$relay_on" == "True" ]]; then
      if systemctl is-active --quiet "mail-warmup-resend@${d}.service"; then
        echo "  [OK] [${lbl}] Warm-up relay MS ativo: mail-warmup-resend@${d}"
      else
        echo "  [FALHA] [${lbl}] Warm-up relay MS inativo: mail-warmup-resend@${d}"
        VERIFY_FAILS=$((VERIFY_FAILS + 1))
      fi
    else
      echo "  [PAUSADO] [${lbl}] Warm-up relay MS aguardando verificacao DNS: mail-warmup-resend@${d}"
    fi
  done

  local port
  for port in 465 587 993 "$PANEL_PORT"; do
    if ss -tulpn 2>/dev/null | grep -qE ":${port}[[:space:]]"; then
      echo "  [OK] Porta escutando: TCP ${port}"
    else
      echo "  [FALHA] Porta nao esta escutando: TCP ${port}"
      VERIFY_FAILS=$((VERIFY_FAILS + 1))
    fi
  done

  local cn_993 cn_587 cn_465
  cn_993="$(openssl s_client -connect "${PRIMARY_MAIL_HOST}:993" -servername "$PRIMARY_MAIL_HOST" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)"
  cn_587="$(openssl s_client -starttls smtp -connect "${PRIMARY_MAIL_HOST}:587" -servername "$PRIMARY_MAIL_HOST" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)"
  cn_465="$(openssl s_client -connect "${PRIMARY_MAIL_HOST}:465" -servername "$PRIMARY_MAIL_HOST" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || true)"

  if [[ "$cn_993" == *"CN=${PRIMARY_MAIL_HOST}"* && "$cn_587" == *"CN=${PRIMARY_MAIL_HOST}"* && "$cn_465" == *"CN=${PRIMARY_MAIL_HOST}"* ]]; then
    echo "  [OK] Certificado TLS valido (CN=${PRIMARY_MAIL_HOST}) nas portas 993, 587 e 465"
  else
    echo "  [AVISO] Certificado TLS provisorio ou pendente: 993='${cn_993}' | 587='${cn_587}' | 465='${cn_465}'"
  fi

  local dns_a dns_mx dns_spf dns_dkim dns_dmarc dns_ptr attempt
  for d in "${DOMAINS[@]}"; do
    lbl="${DOMAIN_LABELS[$d]}"
    local mh="mail.${d}"
    dns_a=""; dns_mx=""; dns_spf=""; dns_dkim=""; dns_dmarc=""
    for attempt in 1 2 3 4; do
      dns_a="$(dig -4 +short A "$mh" @1.1.1.1 2>/dev/null | tail -n1 || true)"
      dns_mx="$(dig -4 +short MX "$d" @1.1.1.1 2>/dev/null | tail -n1 || true)"
      dns_spf="$(dig -4 +short TXT "$d" @1.1.1.1 2>/dev/null | grep -i "v=spf1" | head -n1 || true)"
      dns_dkim="$(dig -4 +short TXT "default._domainkey.${d}" @1.1.1.1 2>/dev/null | head -n1 || true)"
      dns_dmarc="$(dig -4 +short TXT "_dmarc.${d}" @1.1.1.1 2>/dev/null | head -n1 || true)"
      if [[ "$dns_a" == "$SERVER_IP" && "$dns_mx" == *"${mh}"* && -n "$dns_spf" && -n "$dns_dkim" && -n "$dns_dmarc" ]]; then
        break
      fi
      [[ "$attempt" -lt 4 ]] && sleep 6
    done

    [[ "$dns_a" == "$SERVER_IP" ]] && echo "  [OK] [${lbl} - ${d}] DNS A: ${mh} -> ${dns_a}" || { echo "  [FALHA] [${lbl} - ${d}] DNS A esperado ${SERVER_IP}, obtido '${dns_a}'"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
    [[ "$dns_mx" == *"${mh}"* ]] && echo "  [OK] [${lbl} - ${d}] DNS MX: ${dns_mx}" || { echo "  [FALHA] [${lbl} - ${d}] DNS MX sem ${mh} ('${dns_mx}')"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
    [[ -n "$dns_spf" ]] && echo "  [OK] [${lbl} - ${d}] DNS SPF: ${dns_spf}" || { echo "  [FALHA] [${lbl} - ${d}] DNS SPF ausente"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
    [[ -n "$dns_dkim" ]] && echo "  [OK] [${lbl} - ${d}] DNS DKIM (default._domainkey): presente" || { echo "  [FALHA] [${lbl} - ${d}] DNS DKIM ausente"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
    [[ -n "$dns_dmarc" ]] && echo "  [OK] [${lbl} - ${d}] DNS DMARC (_dmarc): presente" || { echo "  [FALHA] [${lbl} - ${d}] DNS DMARC ausente"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }
  done

  dns_ptr="$(dig -4 +short -x "$SERVER_IP" @1.1.1.1 2>/dev/null | tail -n1 || true)"
  if [[ "${dns_ptr%.}" == "$PRIMARY_MAIL_HOST" ]]; then
    echo "  [OK] Reverso PTR: ${SERVER_IP} -> ${dns_ptr}"
  else
    echo "  [AVISO] Reverso PTR atual '${dns_ptr:-vazio}' (recomendado ajustar para ${PRIMARY_MAIL_HOST}. no painel da VPS)"
  fi

  local probe_user="contato@${PRIMARY_DOMAIN}"
  local msg_file="${TMP_DIR}/probe_mail.eml"
  cat <<PROBE > "$msg_file"
From: Verificacao Automatica <${probe_user}>
To: ${probe_user}
Subject: Autoverificacao pos-instalacao ${PRIMARY_DOMAIN}

Teste automatico de autenticacao SMTP (587) e entrega IMAP (993).
PROBE

  if curl -sS --max-time 20 -k --url "smtp://${PRIMARY_MAIL_HOST}:587" --ssl-reqd \
    --mail-from "$probe_user" \
    --mail-rcpt "$probe_user" \
    --user "${probe_user}:${DEFAULT_MAIL_PASS}" \
    -T "$msg_file" >/dev/null 2>&1; then
    echo "  [OK] Envio autenticado SMTP (porta 587 STARTTLS) aceito"
  else
    echo "  [FALHA] Falha no envio autenticado SMTP (porta 587)"
    VERIFY_FAILS=$((VERIFY_FAILS + 1))
  fi

  sleep 2
  local imap_out
  imap_out="$(curl -sS --max-time 20 -k --url "imaps://${PRIMARY_MAIL_HOST}:993/INBOX" \
    --user "${probe_user}:${DEFAULT_MAIL_PASS}" \
    -X "EXAMINE INBOX" 2>&1 || true)"
  if echo "$imap_out" | grep -qiE "EXISTS|OK Examine"; then
    echo "  [OK] Caixa IMAP (porta 993 SSL/TLS) acessivel e autenticado"
  else
    echo "  [FALHA] Falha ao acessar INBOX via IMAP 993: ${imap_out}"
    VERIFY_FAILS=$((VERIFY_FAILS + 1))
  fi

  echo "  -> Ultimos eventos do log de e-mail e warm-up:"
  journalctl -u opendkim -u postfix -u dovecot -n 12 --no-pager 2>/dev/null || true
}

if [[ "$RUN_VERIFY_AT_END" == "yes" ]]; then
  run_final_verification
fi

# Reinicio limpo final de servicos ao concluir
systemctl reload postfix 2>/dev/null || systemctl restart postfix || true
systemctl restart mail-dashboard.service || true
systemctl restart 'mail-warmup@*.service' 2>/dev/null || true
for d in "${DOMAINS[@]}"; do
  if systemctl is-enabled --quiet "mail-warmup-resend@${d}.service" 2>/dev/null; then
    systemctl restart "mail-warmup-resend@${d}.service" || true
  fi
done

echo
echo "============================================================"
echo "  RESUMO DA INSTALACAO"
echo "============================================================"
echo "Servidor (IP)   : ${SERVER_IP}"
echo "Dominios (${#DOMAINS[@]})   :"
for d in "${DOMAINS[@]}"; do
  lbl="${DOMAIN_LABELS[$d]}"
  res_txt="${DYNADOT_DOMAIN_RESULTS[$d]:-Nao processado}"
  echo "  - ${lbl}    : ${d} | DNS: ${res_txt}"
done
echo "Hostname Mail   : ${PRIMARY_MAIL_HOST}"
echo "Certificado SSL : ${SSL_STATUS}"
echo "DNS Dynadot     : ${DYNADOT_STATUS}"
echo "Roteamento      : Microsoft -> Relays | Demais -> VPS Direto"
echo "Painel Web VPS  : http://${SERVER_IP}:${PANEL_PORT} (user: ${PANEL_USER} | pass: ${PANEL_PASS})"
echo "OpenDKIM        : Ativo (default._domainkey para cada dominio)"
echo "Warm-up 24h     : VPS Direto + Relay Microsoft ativos"
echo "Firewall / Seg. : UFW + Fail2Ban ativos"
if [[ "$RUN_VERIFY_AT_END" == "yes" ]]; then
  echo "Verificacao [8] : ${VERIFY_FAILS} falha(s) critica(s) encontrada(s)"
fi
echo "============================================================"

echo
echo "============================================================"
echo "  DADOS DAS CONTAS DE CLIENTES (COPIAR E COLAR)"
echo "============================================================"
for d in "${DOMAINS[@]}"; do
  mh="mail.${d}"
  acct="contato@${d}"
  cat <<CLIENTBLOCK
------------------------------------------------------------
Dominio         : ${d}
E-mail / Login  : ${acct}
Senha           : ${DEFAULT_MAIL_PASS}
Servidor IMAP   : ${mh} (Porta 993 - SSL/TLS)
Servidor SMTP   : ${mh} (Porta 587 STARTTLS / Porta 465 SSL/TLS)
Autenticacao    : Sim (mesmo usuario e senha)
------------------------------------------------------------
CLIENTBLOCK
done
