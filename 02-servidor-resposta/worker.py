Criar e executar o instalador na nova VPS
nano /root/setup-warmup-responder.sh
# Cole o codigo acima, salve (Ctrl+O, Enter) e saia (Ctrl+X)
chmod +x /root/setup-warmup-responder.sh
bash /root/setup-warmup-responder.sh


Validar que ambos os serviços estão ativos:
systemctl is-active warmup-responder.service warmup-responder-panel.service








#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# SERVIDOR DE RESPOSTA DE AQUECIMENTO (WARM-UP REPLY & ENGAGEMENT ENGINE)
# Resgate de Spam + Leitura + Marcacao Importante + Resposta SMTP Nativa
# Painel Web Completo + Banco SQLite + Autodetecao IMAP/SMTP
# Desenvolvido por: Gilliardson SWy
# ==============================================================================

export DEBIAN_FRONTEND=noninteractive

APP_DIR="/opt/warmup-responder"
DATA_DIR="${APP_DIR}/data"
CONF_FILE="${DATA_DIR}/config.json"
DB_FILE="${DATA_DIR}/responder.db"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Execute este script como root (ex.: sudo bash $0)." >&2
  exit 1
fi

SERVER_IP="$(curl -4 -sS --max-time 8 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}' || echo '127.0.0.1')"

ask_val() {
  local label="$1"
  local def_val="${2:-}"
  local secret="${3:-no}"
  local ans=""
  if [[ "$secret" == "yes" ]]; then
    if [[ -n "$def_val" ]]; then
      printf "%s [Enter = manter atual]: " "$label" >/dev/tty
      read -r -s ans </dev/tty
      printf "\n" >/dev/tty
      printf "%s" "${ans:-$def_val}"
    else
      printf "%s: " "$label" >/dev/tty
      read -r -s ans </dev/tty
      printf "\n" >/dev/tty
      printf "%s" "$ans"
    fi
  else
    if [[ -n "$def_val" ]]; then
      printf "%s [%s]: " "$label" "$def_val" >/dev/tty
      read -r ans </dev/tty
      printf "%s" "${ans:-$def_val}"
    else
      printf "%s: " "$label" >/dev/tty
      read -r ans </dev/tty
      printf "%s" "$ans"
    fi
  fi
}

echo "============================================================"
echo "  INSTALADOR: SERVIDOR DE RESPOSTA DE AQUECIMENTO"
echo "  Resgate de Spam + Respostas Reais IMAP/SMTP + Painel Web"
echo "  Desenvolvido por: Gilliardson SWy"
echo "============================================================"
echo

PANEL_PORT="$(ask_val "1) Porta do Painel Web" "8090")"
PANEL_USER="$(ask_val "2) Usuario do Painel Web" "admin")"
PANEL_PASS="$(ask_val "3) Senha do Painel Web" "f5b7307ab1" "yes")"
TARGET_DOMAINS="$(ask_val "4) Dominios remetentes para responder (separados por virgula ou Enter = todos)" "fiscoconformidade.com,abctributos.com")"
REPLY_PROB="$(ask_val "5) Probabilidade de resposta em % (ex: 65)" "65")"
INITIAL_SEEDS="$(ask_val "6) Importar contas seed extras? (email;senha_app separados por | ou Enter = usar padrao)" "")"

echo
echo "--- [1/4] Instalando dependencias (Python3, SQLite, Curl, OpenSSL) ---"
apt-get update -qq
apt-get install -y -qq python3 sqlite3 curl openssl ca-certificates >/dev/null

mkdir -p "$APP_DIR" "$DATA_DIR"
chmod 700 "$DATA_DIR"

echo "--- [2/4] Criando configuracao inicial e banco de dados ---"
python3 - "$CONF_FILE" "$PANEL_PORT" "$PANEL_USER" "$PANEL_PASS" "$TARGET_DOMAINS" "$REPLY_PROB" "$SERVER_IP" <<'PYINIT'
import json, os, sys

conf_path, port, user, pw, doms_raw, prob_raw, ip = sys.argv[1:]
doms = [d.strip().lower() for d in doms_raw.replace(";", ",").split(",") if d.strip()]
try:
    prob = max(5, min(100, int(prob_raw)))
except Exception:
    prob = 65

cfg = {}
if os.path.isfile(conf_path):
    try:
        with open(conf_path, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception:
        cfg = {}

cfg.update({
    "server_ip": ip.strip(),
    "panel_port": int(port or 8090),
    "panel_user": user.strip() or "admin",
    "panel_pass": pw.strip() or "f5b7307ab1",
    "allowed_sender_domains": doms,
    "reply_probability_pct": prob,
    "star_probability_pct": 55,
    "rescue_spam": True,
    "mark_seen": True,
    "active_hour_start": 7,
    "active_hour_end": 22,
    "min_delay_sec": 25,
    "max_delay_sec": 120,
    "cycle_pause_sec": 180,
    "max_msgs_per_account_cycle": 5,
    "developed_by": "Gilliardson SWy",
})

tmp = f"{conf_path}.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
os.replace(tmp, conf_path)
os.chmod(conf_path, 0o600)
PYINIT

echo "--- [3/4] Instalando Motor de Resposta IMAP/SMTP (responder_engine.py) ---"
cat <<'ENGINEPY' > "${APP_DIR}/responder_engine.py"
#!/usr/bin/env python3
import datetime
import email
from email.header import decode_header, make_header
from email.message import EmailMessage
from email.utils import formatdate, make_msgid, parseaddr
import hashlib
import imaplib
import json
import logging
import os
import random
import re
import smtplib
import sqlite3
import ssl
import time

APP_DIR = "/opt/warmup-responder"
DATA_DIR = f"{APP_DIR}/data"
CONF_FILE = f"{DATA_DIR}/config.json"
DB_FILE = f"{DATA_DIR}/responder.db"

DEFAULT_SEED_ACCOUNTS = [
    {
        "email": "claudialuciagomeschaves@gmail.com",
        "password": "".join("qebe dbge rplv tuam".split()),
        "display_name": "CLAUDIA LUCIA GOMES CHAVES",
    },
    {
        "email": "jamillysantosconceicao400@gmail.com",
        "password": "".join("hewb hxeg jrpm jcdv".split()),
        "display_name": "JAMILLY SANTOS DA CONCEIÇÃO",
    },
    {
        "email": "ricardosantosduarte6@gmail.com",
        "password": "".join("fxfo hbgl wnit erhc".split()),
        "display_name": "RICARDO SANTOS DUARTE",
    },
    {
        "email": "luciamariasouzadoprado@gmail.com",
        "password": "".join("wtdi wyvs bhet jvoa".split()),
        "display_name": "LUCIA MARIA SOUZA DO PRADO",
    },
]

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)

PROVIDER_PRESETS = {
    "gmail.com": ("imap.gmail.com", 993, "smtp.gmail.com", 465),
    "googlemail.com": ("imap.gmail.com", 993, "smtp.gmail.com", 465),
    "yahoo.com": ("imap.mail.yahoo.com", 993, "smtp.mail.yahoo.com", 465),
    "yahoo.com.br": ("imap.mail.yahoo.com", 993, "smtp.mail.yahoo.com", 465),
    "zoho.com": ("imap.zoho.com", 993, "smtp.zoho.com", 465),
    "zohomail.com": ("imap.zoho.com", 993, "smtp.zoho.com", 465),
    "icloud.com": ("imap.mail.me.com", 993, "smtp.mail.me.com", 587),
    "me.com": ("imap.mail.me.com", 993, "smtp.mail.me.com", 587),
    "uol.com.br": ("imap.uol.com.br", 993, "smtps.uol.com.br", 587),
    "bol.com.br": ("imap.bol.com.br", 993, "smtps.bol.com.br", 587),
    "terra.com.br": ("imap.terra.com.br", 993, "smtp.terra.com.br", 587),
    "outlook.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "hotmail.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "live.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "msn.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
}

SPAM_FOLDERS = [
    "Spam",
    "Junk",
    "[Gmail]/Spam",
    "[Google Mail]/Spam",
    "INBOX.Spam",
    "INBOX.Junk",
    "Bulk",
    "Bulk Mail",
    "Lixo Eletronico",
    "Lixo Eletrônico",
]

REPLY_OPENERS = [
    "Ola, tudo bem?",
    "Bom dia! Recebi sua mensagem por aqui.",
    "Ola! Tudo certo por ai?",
    "Oi, obrigado pelo envio.",
    "Ola! Passando para confirmar o recebimento.",
]

REPLY_BODIES = [
    "Sua mensagem chegou normalmente na minha caixa de entrada e ja esta tudo alinhado por aqui.",
    "Confirmo que recebi seu e-mail sem problemas. Agradeço pelo retorno e acompanhamento.",
    "Tudo certo com o recebimento da mensagem. Qualquer novidade seguimos falando por aqui.",
    "Mensagem localizada e lida com sucesso. Obrigado pelo contato e pela atualizacao.",
    "Recebido perfeitamente por aqui. Vamos mantendo o alinhamento ao longo da semana.",
]

REPLY_CLOSINGS = [
    "Atenciosamente,",
    "Abraco,",
    "Cordialmente,",
    "Obrigado,",
]


def detect_mail_servers(email_addr):
    dom = email_addr.split("@")[-1].strip().lower() if "@" in email_addr else ""
    if dom in PROVIDER_PRESETS:
        return PROVIDER_PRESETS[dom]
    return (f"mail.{dom}", 993, f"mail.{dom}", 587)


def init_db(seed_defaults=False):
    os.makedirs(DATA_DIR, exist_ok=True)
    conn = sqlite3.connect(DB_FILE)
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.executescript("""
        CREATE TABLE IF NOT EXISTS seed_accounts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            email TEXT UNIQUE NOT NULL,
            password TEXT NOT NULL,
            display_name TEXT DEFAULT '',
            imap_host TEXT NOT NULL,
            imap_port INTEGER NOT NULL DEFAULT 993,
            smtp_host TEXT NOT NULL,
            smtp_port INTEGER NOT NULL DEFAULT 465,
            enabled INTEGER NOT NULL DEFAULT 1,
            consecutive_errors INTEGER NOT NULL DEFAULT 0,
            last_error TEXT DEFAULT '',
            last_checked_at TEXT DEFAULT '',
            rescued_count INTEGER NOT NULL DEFAULT 0,
            read_count INTEGER NOT NULL DEFAULT 0,
            starred_count INTEGER NOT NULL DEFAULT 0,
            replied_count INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS activity_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts TEXT NOT NULL,
            seed_email TEXT NOT NULL,
            sender_email TEXT NOT NULL,
            subject TEXT DEFAULT '',
            msg_uid_hash TEXT UNIQUE NOT NULL,
            rescued_spam INTEGER NOT NULL DEFAULT 0,
            marked_read INTEGER NOT NULL DEFAULT 0,
            marked_starred INTEGER NOT NULL DEFAULT 0,
            replied INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL,
            detail TEXT DEFAULT ''
        );
    """)
    if seed_defaults:
        now_s = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        for item in DEFAULT_SEED_ACCOUNTS:
            em = item["email"].strip().lower()
            pw = "".join((item["password"] or "").split())
            dn = (item.get("display_name") or "").strip()
            ih, ip, sh, sp = detect_mail_servers(em)
            conn.execute("""
                INSERT INTO seed_accounts (email, password, display_name, imap_host, imap_port, smtp_host, smtp_port, enabled, consecutive_errors, last_error, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, '', ?)
                ON CONFLICT(email) DO NOTHING
            """, (em, pw, dn, ih, ip, sh, sp, now_s))
        conn.commit()
    return conn


def load_config():
    default_cfg = {
        "panel_port": 8090,
        "panel_user": "admin",
        "panel_pass": "f5b7307ab1",
        "allowed_sender_domains": [],
        "reply_probability_pct": 65,
        "star_probability_pct": 55,
        "rescue_spam": True,
        "mark_seen": True,
        "active_hour_start": 7,
        "active_hour_end": 22,
        "min_delay_sec": 25,
        "max_delay_sec": 120,
        "cycle_pause_sec": 180,
        "max_msgs_per_account_cycle": 5,
        "developed_by": "Gilliardson SWy",
    }
    if not os.path.isfile(CONF_FILE):
        return default_cfg
    try:
        with open(CONF_FILE, "r", encoding="utf-8") as f:
            loaded = json.load(f)
        default_cfg.update(loaded)
    except Exception:
        pass
    return default_cfg


def decode_mime_header_safe(val):
    if not val:
        return ""
    try:
        return str(make_header(decode_header(val)))
    except Exception:
        return str(val)


def sender_matches_filter(sender_addr, allowed_domains, all_seed_emails):
    s_low = (sender_addr or "").strip().lower()
    if not s_low or "@" not in s_low:
        return False
    if s_low in all_seed_emails:
        return False
    if any(skip in s_low for skip in ("mailer-daemon@", "postmaster@", "no-reply@", "noreply@")):
        return False
    if not allowed_domains:
        return True
    s_dom = s_low.split("@")[-1]
    return s_dom in allowed_domains


def build_human_reply(seed_email, display_name, orig_subject):
    clean_subj = re.sub(r"\[[^\]]+\]", "", orig_subject or "").strip() or "Contato"
    re_subj = clean_subj if clean_subj.lower().startswith("re:") else f"Re: {clean_subj}"
    sign_name = (display_name or seed_email.split("@")[0].replace(".", " ").title()).strip()
    body = (
        f"{random.choice(REPLY_OPENERS)}\n\n"
        f"{random.choice(REPLY_BODIES)}\n\n"
        f"{random.choice(REPLY_CLOSINGS)}\n"
        f"{sign_name}"
    )
    return re_subj, body


def send_reply_via_seed_smtp(acct, to_addr, subject, body, orig_msg_id):
    sender = acct["email"].strip()
    password = "".join((acct["password"] or "").split())
    smtp_host = acct["smtp_host"].strip()
    smtp_port = int(acct["smtp_port"] or 465)

    msg = EmailMessage()
    if acct.get("display_name"):
        msg["From"] = f"{acct['display_name']} <{sender}>"
    else:
        msg["From"] = sender
    msg["To"] = to_addr
    msg["Subject"] = subject
    msg["Date"] = formatdate(localtime=True)
    msg["Message-ID"] = make_msgid(domain=sender.split("@")[-1])
    if orig_msg_id:
        msg["In-Reply-To"] = orig_msg_id
        msg["References"] = orig_msg_id
    msg.set_content(body)

    ctx = ssl.create_default_context()
    if smtp_port == 465:
        try:
            with smtplib.SMTP_SSL(smtp_host, 465, timeout=25, context=ctx) as srv:
                srv.login(sender, password)
                srv.send_message(msg)
        except Exception:
            with smtplib.SMTP(smtp_host, 587, timeout=25) as srv:
                srv.ehlo()
                srv.starttls(context=ctx)
                srv.ehlo()
                srv.login(sender, password)
                srv.send_message(msg)
    else:
        with smtplib.SMTP(smtp_host, smtp_port, timeout=25) as srv:
            srv.ehlo()
            srv.starttls(context=ctx)
            srv.ehlo()
            srv.login(sender, password)
            srv.send_message(msg)


def process_account(conn, acct, cfg, all_seed_emails):
    seed_email = acct["email"].strip().lower()
    imap_host = acct["imap_host"].strip()
    imap_port = int(acct["imap_port"] or 993)
    password = "".join((acct["password"] or "").split())
    allowed_doms = {d.strip().lower() for d in (cfg.get("allowed_sender_domains") or []) if d.strip()}
    reply_prob = float(cfg.get("reply_probability_pct", 65)) / 100.0
    star_prob = float(cfg.get("star_probability_pct", 55)) / 100.0
    max_per_cycle = int(cfg.get("max_msgs_per_account_cycle", 5))
    min_delay = int(cfg.get("min_delay_sec", 25))
    max_delay = int(cfg.get("max_delay_sec", 120))

    now_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    ctx = ssl.create_default_context()
    mail = imaplib.IMAP4_SSL(imap_host, imap_port, ssl_context=ctx, timeout=20)
    mail.login(seed_email, password)

    rescued_now = 0
    read_now = 0
    starred_now = 0
    replied_now = 0

    if cfg.get("rescue_spam", True):
        for folder in SPAM_FOLDERS:
            try:
                typ, _ = mail.select(f'"{folder}"')
                if typ != "OK":
                    continue
                typ, data = mail.search(None, "ALL")
                if typ != "OK" or not data or not data[0]:
                    continue
                nums = data[0].split()[-15:]
                moved_any = False
                for num in nums:
                    _, hdr_data = mail.fetch(num, "(BODY.PEEK[HEADER.FIELDS (FROM SUBJECT MESSAGE-ID)])")
                    if not hdr_data or not hdr_data[0]:
                        continue
                    raw_hdr = hdr_data[0][1]
                    parsed_hdr = email.message_from_bytes(raw_hdr)
                    _, from_addr = parseaddr(parsed_hdr.get("From", ""))
                    if sender_matches_filter(from_addr, allowed_doms, all_seed_emails):
                        cp_typ, _ = mail.copy(num, "INBOX")
                        if cp_typ == "OK":
                            mail.store(num, "+FLAGS", "\\Deleted")
                            rescued_now += 1
                            moved_any = True
                            logging.info("[%s] Resgatado de %s -> INBOX (remetente: %s)", seed_email, folder, from_addr)
                if moved_any:
                    mail.expunge()
            except Exception:
                continue

    typ, _ = mail.select("INBOX")
    if typ == "OK":
        typ, data = mail.search(None, "UNSEEN")
        if typ == "OK" and data and data[0]:
            unseen_nums = data[0].split()[-max_per_cycle:]
            for num in unseen_nums:
                _, msg_data = mail.fetch(num, "(BODY.PEEK[])")
                if not msg_data or not msg_data[0]:
                    continue
                raw_bytes = msg_data[0][1]
                parsed = email.message_from_bytes(raw_bytes)
                _, from_addr = parseaddr(parsed.get("From", ""))
                from_low = (from_addr or "").strip().lower()
                if not sender_matches_filter(from_low, allowed_doms, all_seed_emails):
                    continue

                orig_subj = decode_mime_header_safe(parsed.get("Subject", "Contato"))
                orig_mid = (parsed.get("Message-ID") or "").strip()
                dedup_raw = f"{seed_email}|{orig_mid or (from_low + '|' + orig_subj)}"
                dedup_hash = hashlib.sha256(dedup_raw.encode("utf-8")).hexdigest()

                exists = conn.execute("SELECT 1 FROM activity_log WHERE msg_uid_hash = ?", (dedup_hash,)).fetchone()
                if exists:
                    if cfg.get("mark_seen", True):
                        mail.store(num, "+FLAGS", "\\Seen")
                    continue

                did_seen = 0
                did_star = 0
                did_reply = 0
                status_lbl = "ENGAGED"
                detail_msg = "Lido na INBOX"

                if cfg.get("mark_seen", True):
                    mail.store(num, "+FLAGS", "\\Seen")
                    did_seen = 1
                    read_now += 1

                if random.random() <= star_prob:
                    mail.store(num, "+FLAGS", "\\Flagged")
                    did_star = 1
                    starred_now += 1
                    detail_msg += " + Marcado importante"

                if random.random() <= reply_prob:
                    re_subj, re_body = build_human_reply(seed_email, acct.get("display_name", ""), orig_subj)
                    try:
                        send_reply_via_seed_smtp(acct, from_low, re_subj, re_body, orig_mid)
                        did_reply = 1
                        replied_now += 1
                        status_lbl = "REPLIED"
                        detail_msg += f" + Resposta enviada via {acct['smtp_host']}"
                        logging.info("[%s] Respondeu para %s (%s)", seed_email, from_low, re_subj)
                    except Exception as smtp_exc:
                        status_lbl = "SMTP_ERROR"
                        detail_msg += f" | Erro SMTP resposta: {smtp_exc}"
                        logging.error("[%s] Erro ao responder SMTP para %s: %s", seed_email, from_low, smtp_exc)

                conn.execute("""
                    INSERT OR IGNORE INTO activity_log
                    (ts, seed_email, sender_email, subject, msg_uid_hash, rescued_spam, marked_read, marked_starred, replied, status, detail)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, (
                    datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
                    seed_email,
                    from_low,
                    orig_subj[:180],
                    dedup_hash,
                    1 if rescued_now > 0 else 0,
                    did_seen,
                    did_star,
                    did_reply,
                    status_lbl,
                    detail_msg[:260],
                ))
                conn.commit()

                if max_delay >= min_delay and max_delay > 0:
                    time.sleep(random.randint(min_delay, max_delay))

    try:
        mail.logout()
    except Exception:
        pass

    conn.execute("""
        UPDATE seed_accounts
        SET consecutive_errors = 0,
            last_error = '',
            last_checked_at = ?,
            rescued_count = rescued_count + ?,
            read_count = read_count + ?,
            starred_count = starred_count + ?,
            replied_count = replied_count + ?
        WHERE id = ?
    """, (now_str, rescued_now, read_now, starred_now, replied_now, acct["id"]))
    conn.commit()


def main():
    conn = init_db(seed_defaults=False)
    conn.row_factory = sqlite3.Row
    logging.info("Motor de Resposta de Aquecimento iniciado (Desenvolvido por: Gilliardson SWy).")

    while True:
        cfg = load_config()
        now = datetime.datetime.now()
        h_start = int(cfg.get("active_hour_start", 7))
        h_end = int(cfg.get("active_hour_end", 22))

        if not (h_start <= now.hour < h_end):
            time.sleep(180)
            continue

        rows = conn.execute("SELECT * FROM seed_accounts WHERE enabled = 1 ORDER BY id ASC").fetchall()
        if not rows:
            time.sleep(60)
            continue

        all_seed_emails = {r["email"].strip().lower() for r in rows}
        accounts = [dict(r) for r in rows]
        random.shuffle(accounts)

        for acct in accounts:
            try:
                process_account(conn, acct, cfg, all_seed_emails)
            except Exception as exc:
                err_txt = str(exc)
                new_errs = int(acct.get("consecutive_errors", 0)) + 1
                disable_flag = 0 if new_errs >= 5 else 1
                now_str = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
                conn.execute("""
                    UPDATE seed_accounts
                    SET consecutive_errors = ?,
                        enabled = ?,
                        last_error = ?,
                        last_checked_at = ?
                    WHERE id = ?
                """, (new_errs, disable_flag, err_txt[:260], now_str, acct["id"]))
                conn.commit()
                logging.error("[%s] Falha no ciclo (%d/5): %s", acct["email"], new_errs, err_txt)

            time.sleep(random.randint(8, 22))

        pause_sec = max(30, int(cfg.get("cycle_pause_sec", 180)))
        time.sleep(pause_sec)


if __name__ == "__main__":
    main()
ENGINEPY
chmod 750 "${APP_DIR}/responder_engine.py"

echo "--- [4/4] Instalando Painel Web Completo (dashboard_server.py) ---"
cat <<'PANELPY' > "${APP_DIR}/dashboard_server.py"
#!/usr/bin/env python3
import base64
import csv
import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import imaplib
import json
import os
import smtplib
import sqlite3
import ssl
import subprocess
from urllib.parse import urlparse

APP_DIR = "/opt/warmup-responder"
DATA_DIR = f"{APP_DIR}/data"
CONF_FILE = f"{DATA_DIR}/config.json"
DB_FILE = f"{DATA_DIR}/responder.db"

PROVIDER_PRESETS = {
    "gmail.com": ("imap.gmail.com", 993, "smtp.gmail.com", 465),
    "googlemail.com": ("imap.gmail.com", 993, "smtp.gmail.com", 465),
    "yahoo.com": ("imap.mail.yahoo.com", 993, "smtp.mail.yahoo.com", 465),
    "yahoo.com.br": ("imap.mail.yahoo.com", 993, "smtp.mail.yahoo.com", 465),
    "zoho.com": ("imap.zoho.com", 993, "smtp.zoho.com", 465),
    "zohomail.com": ("imap.zoho.com", 993, "smtp.zoho.com", 465),
    "icloud.com": ("imap.mail.me.com", 993, "smtp.mail.me.com", 587),
    "uol.com.br": ("imap.uol.com.br", 993, "smtps.uol.com.br", 587),
    "bol.com.br": ("imap.bol.com.br", 993, "smtps.bol.com.br", 587),
    "terra.com.br": ("imap.terra.com.br", 993, "smtp.terra.com.br", 587),
    "outlook.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "hotmail.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "live.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
    "msn.com": ("outlook.office365.com", 993, "smtp-mail.outlook.com", 587),
}


def detect_servers(email_addr):
    dom = email_addr.split("@")[-1].strip().lower() if "@" in email_addr else ""
    if dom in PROVIDER_PRESETS:
        return PROVIDER_PRESETS[dom]
    return (f"mail.{dom}", 993, f"mail.{dom}", 587)


def get_conn():
    os.makedirs(DATA_DIR, exist_ok=True)
    conn = sqlite3.connect(DB_FILE)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.executescript("""
        CREATE TABLE IF NOT EXISTS seed_accounts (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            email TEXT UNIQUE NOT NULL,
            password TEXT NOT NULL,
            display_name TEXT DEFAULT '',
            imap_host TEXT NOT NULL,
            imap_port INTEGER NOT NULL DEFAULT 993,
            smtp_host TEXT NOT NULL,
            smtp_port INTEGER NOT NULL DEFAULT 465,
            enabled INTEGER NOT NULL DEFAULT 1,
            consecutive_errors INTEGER NOT NULL DEFAULT 0,
            last_error TEXT DEFAULT '',
            last_checked_at TEXT DEFAULT '',
            rescued_count INTEGER NOT NULL DEFAULT 0,
            read_count INTEGER NOT NULL DEFAULT 0,
            starred_count INTEGER NOT NULL DEFAULT 0,
            replied_count INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS activity_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts TEXT NOT NULL,
            seed_email TEXT NOT NULL,
            sender_email TEXT NOT NULL,
            subject TEXT DEFAULT '',
            msg_uid_hash TEXT UNIQUE NOT NULL,
            rescued_spam INTEGER NOT NULL DEFAULT 0,
            marked_read INTEGER NOT NULL DEFAULT 0,
            marked_starred INTEGER NOT NULL DEFAULT 0,
            replied INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL,
            detail TEXT DEFAULT ''
        );
    """)
    return conn


def load_conf():
    default_cfg = {
        "server_ip": "",
        "panel_port": 8090,
        "panel_user": "admin",
        "panel_pass": "f5b7307ab1",
        "allowed_sender_domains": [],
        "reply_probability_pct": 65,
        "star_probability_pct": 55,
        "rescue_spam": True,
        "mark_seen": True,
        "active_hour_start": 7,
        "active_hour_end": 22,
        "min_delay_sec": 25,
        "max_delay_sec": 120,
        "cycle_pause_sec": 180,
        "max_msgs_per_account_cycle": 5,
        "developed_by": "Gilliardson SWy",
    }
    if os.path.isfile(CONF_FILE):
        try:
            with open(CONF_FILE, "r", encoding="utf-8") as f:
                default_cfg.update(json.load(f))
        except Exception:
            pass
    return default_cfg


def save_conf(updates):
    cfg = load_conf()
    cfg.update(updates)
    tmp = f"{CONF_FILE}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    os.replace(tmp, CONF_FILE)
    os.chmod(CONF_FILE, 0o600)
    return cfg


def test_account_credentials(email_addr, password, imap_host, imap_port, smtp_host, smtp_port):
    password = "".join((password or "").split())
    ctx = ssl.create_default_context()
    imap_ok = False
    smtp_ok = False
    imap_msg = ""
    smtp_msg = ""

    try:
        m = imaplib.IMAP4_SSL(imap_host, int(imap_port), ssl_context=ctx, timeout=12)
        m.login(email_addr, password)
        m.select("INBOX")
        m.logout()
        imap_ok = True
        imap_msg = f"IMAP OK ({imap_host}:{imap_port})"
    except Exception as exc:
        imap_msg = f"Falha IMAP: {exc}"

    try:
        sp = int(smtp_port)
        if sp == 465:
            try:
                with smtplib.SMTP_SSL(smtp_host, 465, timeout=15, context=ctx) as s:
                    s.login(email_addr, password)
                smtp_ok = True
                smtp_msg = f"SMTP OK ({smtp_host}:465)"
            except Exception:
                with smtplib.SMTP(smtp_host, 587, timeout=15) as s:
                    s.ehlo()
                    s.starttls(context=ctx)
                    s.ehlo()
                    s.login(email_addr, password)
                smtp_ok = True
                smtp_msg = f"SMTP OK ({smtp_host}:587 fallback)"
        else:
            with smtplib.SMTP(smtp_host, sp, timeout=15) as s:
                s.ehlo()
                s.starttls(context=ctx)
                s.ehlo()
                s.login(email_addr, password)
            smtp_ok = True
            smtp_msg = f"SMTP OK ({smtp_host}:{sp})"
    except Exception as exc:
        smtp_msg = f"Falha SMTP: {exc}"

    return {"ok": (imap_ok and smtp_ok), "imap_ok": imap_ok, "smtp_ok": smtp_ok, "message": f"{imap_msg} | {smtp_msg}"}


HTML_UI = r"""<!doctype html>
<html lang="pt-BR">
<head>
  <meta charset="utf-8">
  <title>Servidor de Resposta de Aquecimento — Desenvolvido por Gilliardson SWy</title>
  <style>
    * { box-sizing: border-box; }
    body { font-family: Arial, sans-serif; background: #0d1016; color: #e6e9ef; margin: 0; padding: 20px; }
    .top { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 12px; margin-bottom: 16px; }
    h1 { margin: 0; font-size: 21px; }
    .sig { color: #60a5fa; font-weight: bold; font-size: 12px; margin-top: 3px; }
    .tabs { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 16px; border-bottom: 1px solid #232936; padding-bottom: 10px; }
    .tab-btn { background: #161b24; color: #cbd5e1; border: 1px solid #262e3d; border-radius: 7px; padding: 9px 14px; cursor: pointer; font-size: 13px; font-weight: bold; }
    .tab-btn.active { background: #2563eb; color: #fff; border-color: #3b82f6; }
    .tab-panel { display: none; }
    .tab-panel.active { display: block; }
    .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(170px, 1fr)); gap: 12px; margin-bottom: 18px; }
    .card { background: #161b24; border: 1px solid #242b38; border-radius: 8px; padding: 14px; }
    .card .lbl { font-size: 11px; color: #94a3b8; text-transform: uppercase; }
    .card .val { font-size: 22px; font-weight: bold; margin-top: 5px; }
    .section { background: #161b24; border: 1px solid #242b38; border-radius: 8px; padding: 16px; margin-bottom: 16px; }
    .section h2 { margin: 0 0 12px; font-size: 15px; }
    .hint { background: #1c2432; border-left: 3px solid #f59e0b; padding: 8px 12px; font-size: 12px; color: #cbd5e1; margin-bottom: 12px; border-radius: 4px; }
    .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 10px; margin-bottom: 12px; }
    label { display: block; font-size: 11px; color: #94a3b8; margin-bottom: 4px; }
    input, select, textarea { width: 100%; background: #0f131a; color: #e6e9ef; border: 1px solid #2a3242; border-radius: 6px; padding: 8px; font-size: 12px; }
    textarea { height: 85px; }
    .btn { background: #2563eb; color: #fff; border: none; border-radius: 6px; padding: 8px 13px; cursor: pointer; font-size: 12px; font-weight: bold; }
    .btn:hover { opacity: 0.92; }
    .btn.ok { background: #15803d; }
    .btn.warn { background: #b91c1c; }
    .btn.sec { background: #293241; }
    .toolbar { display: flex; gap: 8px; flex-wrap: wrap; align-items: center; margin-bottom: 10px; }
    table { width: 100%; border-collapse: collapse; font-size: 12px; }
    th, td { text-align: left; padding: 9px 10px; border-bottom: 1px solid #222936; vertical-align: top; }
    th { background: #1d232f; color: #cbd5e1; }
    .badge { padding: 2px 8px; border-radius: 999px; font-size: 11px; font-weight: bold; display: inline-block; }
    .OK, .REPLIED { background: #143824; color: #4ade80; }
    .ENGAGED { background: #172f4a; color: #60a5fa; }
    .PAUSADO { background: #3b2f13; color: #facc15; }
    .FALHA, .SMTP_ERROR { background: #42191c; color: #f87171; }
    .msg { margin-top: 8px; font-size: 12px; color: #4ade80; min-height: 18px; }
    pre { background: #0d1016; border: 1px solid #222936; border-radius: 6px; padding: 10px; font-size: 11px; max-height: 280px; overflow-y: auto; white-space: pre-wrap; }
    footer { margin-top: 22px; text-align: center; font-size: 12px; color: #64748b; }
  </style>
</head>
<body>
  <div class="top">
    <div>
      <h1>Servidor de Resposta de Aquecimento (IMAP + SMTP Engine)</h1>
      <div class="sig">Desenvolvido por: Gilliardson SWy | <span id="svcState">Verificando motor...</span></div>
    </div>
    <div class="toolbar" style="margin:0;">
      <button class="btn sec" id="btnRefresh" type="button">Atualizar</button>
      <button class="btn ok" id="btnRestartEngine" type="button">Reiniciar Motor</button>
    </div>
  </div>

  <div class="tabs">
    <button class="tab-btn active" data-tab="overview" type="button">1. Visao Geral</button>
    <button class="tab-btn" data-tab="accounts" type="button">2. Contas Seed (IMAP/SMTP)</button>
    <button class="tab-btn" data-tab="settings" type="button">3. Regras & Probabilidades</button>
    <button class="tab-btn" data-tab="logs" type="button">4. Historico & Logs</button>
  </div>

  <div id="tab-overview" class="tab-panel active">
    <div class="grid" id="kpis"></div>
    <div class="section">
      <h2>Status das Contas Seed Conectadas</h2>
      <table>
        <thead>
          <tr><th>Conta Seed</th><th>Servidores (IMAP / SMTP)</th><th>Status</th><th>Resgatados Spam</th><th>Lidos</th><th>Importantes</th><th>Respostas (Re:)</th><th>Ultima Checagem / Erro</th></tr>
        </thead>
        <tbody id="ovAccounts"></tbody>
      </table>
    </div>
  </div>

  <div id="tab-accounts" class="tab-panel">
    <div class="section">
      <h2>Adicionar Nova Conta Seed (Gmail, Zoho, Yahoo ou Dominio Proprio)</h2>
      <div class="hint">
        <b>Nota:</b> Contas gratuitas pessoais <code>@outlook.com</code> e <code>@hotmail.com</code> tiveram o acesso IMAP/SMTP por senha bloqueado pela Microsoft. Para aquecer Microsoft, encaminhe o Outlook para um Gmail conectado aqui ou utilize Gmail, Zoho Mail, Yahoo Mail ou dominio proprio com Senha de App.
      </div>
      <div class="form-grid">
        <div><label>E-mail da Conta Seed</label><input type="email" id="accEmail" placeholder="conta.real@gmail.com"></div>
        <div><label>Senha de App / Senha SMTP-IMAP</label><input type="password" id="accPass" placeholder="xxxx xxxx xxxx xxxx"></div>
        <div><label>Nome de Exibicao (opcional)</label><input type="text" id="accName" placeholder="Carlos Mendes"></div>
        <div><label>IMAP Host (vazio = auto)</label><input type="text" id="accImapHost" placeholder="auto"></div>
        <div><label>IMAP Porta</label><input type="number" id="accImapPort" value="993"></div>
        <div><label>SMTP Host (vazio = auto)</label><input type="text" id="accSmtpHost" placeholder="auto"></div>
        <div><label>SMTP Porta (vazio = auto)</label><input type="number" id="accSmtpPort" placeholder="auto"></div>
      </div>
      <div class="toolbar">
        <button class="btn ok" id="btnAddAccount" type="button">Testar e Salvar Conta</button>
        <button class="btn sec" id="btnTestOnly" type="button">Apenas Testar Conexao IMAP/SMTP</button>
      </div>
      <div class="msg" id="accFeedback"></div>
    </div>

    <div class="section">
      <h2>Importacao em Massa (1 conta por linha: email;senha_app;nome_opcional)</h2>
      <textarea id="bulkInput" placeholder="joao.silva@gmail.com;abcd efgh ijkl mnop;Joao Silva&#10;maria.souza@zoho.com;SenhaForte123;Maria Souza"></textarea>
      <div class="toolbar" style="margin-top:8px;">
        <button class="btn" id="btnBulkImport" type="button">Importar Lista</button>
      </div>
      <div class="msg" id="bulkFeedback"></div>
    </div>

    <div class="section">
      <h2>Gerenciar Contas Cadastradas</h2>
      <table>
        <thead>
          <tr><th>Conta</th><th>IMAP</th><th>SMTP</th><th>Status</th><th>Acoes</th></tr>
        </thead>
        <tbody id="manageAccounts"></tbody>
      </table>
    </div>
  </div>

  <div id="tab-settings" class="tab-panel">
    <div class="section">
      <h2>Parametros de Comportamento Humano & Filtros</h2>
      <div class="form-grid">
        <div><label>Dominios remetentes permitidos (virgula; vazio = todos)</label><input type="text" id="cfgDomains" placeholder="fiscoconformidade.com,abctributos.com"></div>
        <div><label>Probabilidade de Resposta (%)</label><input type="number" id="cfgReplyProb" min="0" max="100" value="65"></div>
        <div><label>Probabilidade de Marcar Importante/Estrela (%)</label><input type="number" id="cfgStarProb" min="0" max="100" value="55"></div>
        <div><label>Resgatar mensagens da pasta Spam/Junk?</label><select id="cfgRescue"><option value="true">Sim (recomendado)</option><option value="false">Nao</option></select></div>
        <div><label>Hora inicial de atividade (0-23)</label><input type="number" id="cfgHStart" min="0" max="23" value="7"></div>
        <div><label>Hora final de atividade (1-24)</label><input type="number" id="cfgHEnd" min="1" max="24" value="22"></div>
        <div><label>Delay minimo entre acoes (segundos)</label><input type="number" id="cfgMinDelay" min="5" max="600" value="25"></div>
        <div><label>Delay maximo entre acoes (segundos)</label><input type="number" id="cfgMaxDelay" min="10" max="900" value="120"></div>
        <div><label>Pausa entre ciclos completos (segundos)</label><input type="number" id="cfgCyclePause" min="30" max="3600" value="180"></div>
      </div>
      <button class="btn ok" id="btnSaveSettings" type="button">Salvar Configuracoes</button>
      <div class="msg" id="cfgFeedback"></div>
    </div>
  </div>

  <div id="tab-logs" class="tab-panel">
    <div class="section">
      <h2>Ultimas Interacoes & Respostas Enviadas</h2>
      <table>
        <thead>
          <tr><th>Data/Hora</th><th>Conta Seed</th><th>Remetente Aquecido</th><th>Assunto</th><th>Status</th><th>Detalhe</th></tr>
        </thead>
        <tbody id="logRows"></tbody>
      </table>
    </div>
    <div class="section">
      <h2>Log do Servico Systemd (warmup-responder)</h2>
      <pre id="sysLogBox"></pre>
    </div>
  </div>

  <footer>Servidor de Resposta de Aquecimento — Desenvolvido por <b>Gilliardson SWy</b></footer>

  <script>
    let cfgLoaded = false;

    function openTab(name) {
      document.querySelectorAll('.tab-btn').forEach(b => b.classList.toggle('active', b.dataset.tab === name));
      document.querySelectorAll('.tab-panel').forEach(p => p.classList.toggle('active', p.id === 'tab-' + name));
    }
    document.querySelectorAll('.tab-btn').forEach(b => b.addEventListener('click', () => openTab(b.dataset.tab)));

    function badge(st) {
      if (st === 'OK' || st === 'REPLIED' || st === 1 || st === true) return `<span class="badge OK">${st === 1 || st === true ? 'ATIVO' : st}</span>`;
      if (st === 'ENGAGED') return `<span class="badge ENGAGED">LIDO/RESGATADO</span>`;
      if (st === 'PAUSADO' || st === 0 || st === false) return `<span class="badge PAUSADO">PAUSADO</span>`;
      return `<span class="badge FALHA">${st}</span>`;
    }

    async function loadAll() {
      const r = await fetch('/api/overview?ts=' + Date.now(), {cache: 'no-store'});
      const d = await r.json();

      document.getElementById('svcState').innerText = `Motor: ${d.engine_status} | Atualizado: ${d.updated_at}`;

      document.getElementById('kpis').innerHTML = `
        <div class="card"><div class="lbl">Contas Seed Ativas</div><div class="val">${d.totals.active_accounts} / ${d.totals.total_accounts}</div></div>
        <div class="card"><div class="lbl">Resgatados do Spam</div><div class="val">${d.totals.rescued}</div></div>
        <div class="card"><div class="lbl">Marcados como Lidos</div><div class="val">${d.totals.read}</div></div>
        <div class="card"><div class="lbl">Marcados Importantes</div><div class="val">${d.totals.starred}</div></div>
        <div class="card"><div class="lbl">Respostas Reais (Re:)</div><div class="val">${d.totals.replied}</div></div>
      `;

      document.getElementById('ovAccounts').innerHTML = d.accounts.map(a => `
        <tr>
          <td><b>${a.email}</b><br><span style="color:#94a3b8">${a.display_name || ''}</span></td>
          <td>${a.imap_host}:${a.imap_port}<br>${a.smtp_host}:${a.smtp_port}</td>
          <td>${badge(a.enabled)}</td>
          <td>${a.rescued_count}</td>
          <td>${a.read_count}</td>
          <td>${a.starred_count}</td>
          <td><b>${a.replied_count}</b></td>
          <td>${a.last_checked_at || '-'}<br><span style="color:#f87171">${a.last_error || ''}</span></td>
        </tr>
      `).join('');

      document.getElementById('manageAccounts').innerHTML = d.accounts.map(a => `
        <tr>
          <td><b>${a.email}</b></td>
          <td>${a.imap_host}:${a.imap_port}</td>
          <td>${a.smtp_host}:${a.smtp_port}</td>
          <td>${badge(a.enabled)}</td>
          <td>
            <button class="btn sec" onclick="toggleAcc(${a.id}, ${a.enabled ? 0 : 1})">${a.enabled ? 'Pausar' : 'Ativar'}</button>
            <button class="btn warn" onclick="delAcc(${a.id})">Excluir</button>
          </td>
        </tr>
      `).join('');

      document.getElementById('logRows').innerHTML = d.logs.map(l => `
        <tr>
          <td>${l.ts}</td>
          <td>${l.seed_email}</td>
          <td>${l.sender_email}</td>
          <td>${l.subject}</td>
          <td>${badge(l.status)}</td>
          <td>${l.detail}</td>
        </tr>
      `).join('');

      document.getElementById('sysLogBox').innerText = d.systemd_log || 'Sem logs recentes.';

      if (!cfgLoaded && d.config) {
        document.getElementById('cfgDomains').value = (d.config.allowed_sender_domains || []).join(', ');
        document.getElementById('cfgReplyProb').value = d.config.reply_probability_pct ?? 65;
        document.getElementById('cfgStarProb').value = d.config.star_probability_pct ?? 55;
        document.getElementById('cfgRescue').value = d.config.rescue_spam ? 'true' : 'false';
        document.getElementById('cfgHStart').value = d.config.active_hour_start ?? 7;
        document.getElementById('cfgHEnd').value = d.config.active_hour_end ?? 22;
        document.getElementById('cfgMinDelay').value = d.config.min_delay_sec ?? 25;
        document.getElementById('cfgMaxDelay').value = d.config.max_delay_sec ?? 120;
        document.getElementById('cfgCyclePause').value = d.config.cycle_pause_sec ?? 180;
        cfgLoaded = true;
      }
    }

    async function postApi(url, body) {
      const r = await fetch(url, {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify(body)
      });
      return await r.json();
    }

    async function toggleAcc(id, enabled) {
      await postApi('/api/account/toggle', {id, enabled});
      await loadAll();
    }

    async function delAcc(id) {
      if (!confirm('Remover esta conta seed?')) return;
      await postApi('/api/account/delete', {id});
      await loadAll();
    }

    document.getElementById('btnRefresh').addEventListener('click', loadAll);
    document.getElementById('btnRestartEngine').addEventListener('click', async () => {
      await postApi('/api/restart-engine', {});
      await loadAll();
    });

    document.getElementById('btnTestOnly').addEventListener('click', async () => {
      document.getElementById('accFeedback').innerText = 'Testando conexao IMAP e SMTP...';
      const res = await postApi('/api/account/test', {
        email: document.getElementById('accEmail').value,
        password: document.getElementById('accPass').value,
        imap_host: document.getElementById('accImapHost').value,
        imap_port: document.getElementById('accImapPort').value,
        smtp_host: document.getElementById('accSmtpHost').value,
        smtp_port: document.getElementById('accSmtpPort').value,
      });
      document.getElementById('accFeedback').innerText = res.message;
    });

    document.getElementById('btnAddAccount').addEventListener('click', async () => {
      document.getElementById('accFeedback').innerText = 'Validando e salvando conta...';
      const res = await postApi('/api/account/add', {
        email: document.getElementById('accEmail').value,
        password: document.getElementById('accPass').value,
        display_name: document.getElementById('accName').value,
        imap_host: document.getElementById('accImapHost').value,
        imap_port: document.getElementById('accImapPort').value,
        smtp_host: document.getElementById('accSmtpHost').value,
        smtp_port: document.getElementById('accSmtpPort').value,
      });
      document.getElementById('accFeedback').innerText = res.message;
      if (res.ok) {
        document.getElementById('accEmail').value = '';
        document.getElementById('accPass').value = '';
        document.getElementById('accName').value = '';
      }
      await loadAll();
    });

    document.getElementById('btnBulkImport').addEventListener('click', async () => {
      const res = await postApi('/api/account/bulk', {raw: document.getElementById('bulkInput').value});
      document.getElementById('bulkFeedback').innerText = res.message;
      await loadAll();
    });

    document.getElementById('btnSaveSettings').addEventListener('click', async () => {
      const doms = document.getElementById('cfgDomains').value.split(/[,;\n]+/).map(s => s.trim().toLowerCase()).filter(Boolean);
      const res = await postApi('/api/settings', {
        allowed_sender_domains: doms,
        reply_probability_pct: parseInt(document.getElementById('cfgReplyProb').value, 10),
        star_probability_pct: parseInt(document.getElementById('cfgStarProb').value, 10),
        rescue_spam: document.getElementById('cfgRescue').value === 'true',
        active_hour_start: parseInt(document.getElementById('cfgHStart').value, 10),
        active_hour_end: parseInt(document.getElementById('cfgHEnd').value, 10),
        min_delay_sec: parseInt(document.getElementById('cfgMinDelay').value, 10),
        max_delay_sec: parseInt(document.getElementById('cfgMaxDelay').value, 10),
        cycle_pause_sec: parseInt(document.getElementById('cfgCyclePause').value, 10),
      });
      document.getElementById('cfgFeedback').innerText = res.message;
      await loadAll();
    });

    loadAll();
    setInterval(loadAll, 20000);
  </script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def check_auth(self):
        cfg = load_conf()
        expected = base64.b64encode(f"{cfg['panel_user']}:{cfg['panel_pass']}".encode()).decode()
        if self.headers.get("Authorization", "") == f"Basic {expected}":
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="Warmup Responder - Desenvolvido por Gilliardson SWy"')
        self.end_headers()
        return False

    def send_json(self, code, data):
        raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_HEAD(self):
        if not self.check_auth():
            return
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        if not self.check_auth():
            return
        path = urlparse(self.path).path
        if path == "/api/overview":
            conn = get_conn()
            accts = [dict(r) for r in conn.execute("SELECT id, email, display_name, imap_host, imap_port, smtp_host, smtp_port, enabled, consecutive_errors, last_error, last_checked_at, rescued_count, read_count, starred_count, replied_count FROM seed_accounts ORDER BY id DESC").fetchall()]
            logs = [dict(r) for r in conn.execute("SELECT * FROM activity_log ORDER BY id DESC LIMIT 120").fetchall()]
            conn.close()

            eng_active = subprocess.run(["systemctl", "is-active", "--quiet", "warmup-responder.service"]).returncode == 0
            sys_log = subprocess.run(["journalctl", "-u", "warmup-responder.service", "-n", "30", "--no-pager"], capture_output=True, text=True).stdout

            totals = {
                "total_accounts": len(accts),
                "active_accounts": sum(1 for a in accts if a["enabled"]),
                "rescued": sum(int(a["rescued_count"] or 0) for a in accts),
                "read": sum(int(a["read_count"] or 0) for a in accts),
                "starred": sum(int(a["starred_count"] or 0) for a in accts),
                "replied": sum(int(a["replied_count"] or 0) for a in accts),
            }
            cfg = load_conf()
            safe_cfg = {k: v for k, v in cfg.items() if k != "panel_pass"}
            self.send_json(200, {
                "updated_at": datetime.datetime.now().strftime("%d/%m/%Y %H:%M:%S"),
                "engine_status": "ATIVO" if eng_active else "PARADO",
                "totals": totals,
                "accounts": accts,
                "logs": logs,
                "systemd_log": sys_log,
                "config": safe_cfg,
            })
            return

        raw = HTML_UI.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        if not self.check_auth():
            return
        path = urlparse(self.path).path
        length = int(self.headers.get("Content-Length", "0") or "0")
        data = json.loads(self.rfile.read(length).decode("utf-8", errors="replace") or "{}")

        if path == "/api/account/test":
            em = str(data.get("email") or "").strip().lower()
            pw = "".join(str(data.get("password") or "").split())
            ih_def, ip_def, sh_def, sp_def = detect_servers(em)
            raw_ih = str(data.get("imap_host") or "").strip()
            raw_sh = str(data.get("smtp_host") or "").strip()
            ih = raw_ih or ih_def
            ip = int(data.get("imap_port") or ip_def) if raw_ih else ip_def
            sh = raw_sh or sh_def
            sp = int(data.get("smtp_port") or sp_def) if raw_sh else sp_def
            res = test_account_credentials(em, pw, ih, ip, sh, sp)
            self.send_json(200, res)
            return

        if path == "/api/account/add":
            em = str(data.get("email") or "").strip().lower()
            pw = "".join(str(data.get("password") or "").split())
            dn = str(data.get("display_name") or "").strip()
            if "@" not in em or not pw:
                self.send_json(200, {"ok": False, "message": "Informe e-mail e senha de app validos."})
                return
            ih_def, ip_def, sh_def, sp_def = detect_servers(em)
            raw_ih = str(data.get("imap_host") or "").strip()
            raw_sh = str(data.get("smtp_host") or "").strip()
            ih = raw_ih or ih_def
            ip = int(data.get("imap_port") or ip_def) if raw_ih else ip_def
            sh = raw_sh or sh_def
            sp = int(data.get("smtp_port") or sp_def) if raw_sh else sp_def

            chk = test_account_credentials(em, pw, ih, ip, sh, sp)
            if not chk["ok"]:
                self.send_json(200, {"ok": False, "message": f"Nao foi possivel validar login: {chk['message']}"})
                return

            conn = get_conn()
            now_s = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            conn.execute("""
                INSERT INTO seed_accounts (email, password, display_name, imap_host, imap_port, smtp_host, smtp_port, enabled, consecutive_errors, last_error, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, '', ?)
                ON CONFLICT(email) DO UPDATE SET
                    password=excluded.password,
                    display_name=excluded.display_name,
                    imap_host=excluded.imap_host,
                    imap_port=excluded.imap_port,
                    smtp_host=excluded.smtp_host,
                    smtp_port=excluded.smtp_port,
                    enabled=1,
                    consecutive_errors=0,
                    last_error=''
            """, (em, pw, dn, ih, ip, sh, sp, now_s))
            conn.commit()
            conn.close()
            self.send_json(200, {"ok": True, "message": f"Conta {em} validada e salva com sucesso ({chk['message']})."})
            return

        if path == "/api/account/bulk":
            raw = str(data.get("raw") or "")
            conn = get_conn()
            now_s = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
            added = 0
            for ln in raw.splitlines():
                s = ln.strip()
                if not s or s.startswith("#"):
                    continue
                sep = ";" if ";" in s else ("," if "," in s else "|")
                parts = [p.strip() for p in next(csv.reader([s], delimiter=sep))]
                em = parts[0].lower() if len(parts) >= 1 else ""
                pw = "".join(parts[1].split()) if len(parts) >= 2 else ""
                dn = parts[2] if len(parts) >= 3 else ""
                if "@" not in em or not pw:
                    continue
                ih, ip, sh, sp = detect_servers(em)
                conn.execute("""
                    INSERT INTO seed_accounts (email, password, display_name, imap_host, imap_port, smtp_host, smtp_port, enabled, consecutive_errors, last_error, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, '', ?)
                    ON CONFLICT(email) DO UPDATE SET password=excluded.password, display_name=excluded.display_name, enabled=1, consecutive_errors=0
                """, (em, pw, dn, ih, ip, sh, sp, now_s))
                added += 1
            conn.commit()
            conn.close()
            self.send_json(200, {"ok": True, "message": f"{added} conta(s) importada(s) com autodetecao IMAP/SMTP."})
            return

        if path == "/api/account/toggle":
            conn = get_conn()
            conn.execute("UPDATE seed_accounts SET enabled = ?, consecutive_errors = 0, last_error = '' WHERE id = ?", (int(data.get("enabled", 1)), int(data.get("id", 0))))
            conn.commit()
            conn.close()
            self.send_json(200, {"ok": True})
            return

        if path == "/api/account/delete":
            conn = get_conn()
            conn.execute("DELETE FROM seed_accounts WHERE id = ?", (int(data.get("id", 0)),))
            conn.commit()
            conn.close()
            self.send_json(200, {"ok": True})
            return

        if path == "/api/settings":
            save_conf(data)
            self.send_json(200, {"ok": True, "message": "Parametros salvos e aplicados imediatamente."})
            return

        if path == "/api/restart-engine":
            subprocess.run(["systemctl", "restart", "warmup-responder.service"], check=False)
            self.send_json(200, {"ok": True})
            return

        self.send_json(404, {"ok": False, "message": "Rota nao encontrada."})


def main():
    cfg = load_conf()
    port = int(cfg.get("panel_port", 8090))
    ThreadingHTTPServer.allow_reuse_address = True
    srv = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    srv.serve_forever()


if __name__ == "__main__":
    main()
PANELPY
chmod 750 "${APP_DIR}/dashboard_server.py"

python3 - "$INITIAL_SEEDS" <<'PYSEED'
import datetime, sys
sys.path.insert(0, "/opt/warmup-responder")
import responder_engine as eng

conn = eng.init_db(seed_defaults=True)
raw = sys.argv[1].strip()
if raw:
    now_s = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    for item in raw.split("|"):
        parts = [p.strip() for p in item.split(";")]
        em = parts[0].lower() if len(parts) >= 1 else ""
        pw = "".join(parts[1].split()) if len(parts) >= 2 else ""
        dn = parts[2].strip() if len(parts) >= 3 else ""
        if "@" in em and pw:
            ih, ip, sh, sp = eng.detect_mail_servers(em)
            conn.execute("""
                INSERT INTO seed_accounts (email, password, display_name, imap_host, imap_port, smtp_host, smtp_port, enabled, consecutive_errors, last_error, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, '', ?)
                ON CONFLICT(email) DO UPDATE SET password=excluded.password, display_name=excluded.display_name, enabled=1, consecutive_errors=0, last_error=''
            """, (em, pw, dn, ih, ip, sh, sp, now_s))
    conn.commit()
conn.close()
PYSEED

cat <<'SVC1' > /etc/systemd/system/warmup-responder.service
[Unit]
Description=Warm-up Reply & Spam Rescue Engine (Desenvolvido por Gilliardson SWy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/warmup-responder
ExecStart=/usr/bin/python3 /opt/warmup-responder/responder_engine.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
SVC1

cat <<'SVC2' > /etc/systemd/system/warmup-responder-panel.service
[Unit]
Description=Warm-up Reply Web Dashboard (Desenvolvido por Gilliardson SWy)
After=network-online.target warmup-responder.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/warmup-responder
ExecStart=/usr/bin/python3 /opt/warmup-responder/dashboard_server.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
SVC2

systemctl daemon-reload
systemctl enable --now warmup-responder.service warmup-responder-panel.service

echo
echo "============================================================"
echo "  SERVIDOR DE RESPOSTA DE AQUECIMENTO INSTALADO COM SUCESSO!"
echo "  Desenvolvido por: Gilliardson SWy"
echo "============================================================"
echo "Painel Web : http://${SERVER_IP}:${PANEL_PORT}"
echo "Usuario    : ${PANEL_USER}"
echo "Senha      : ${PANEL_PASS}"
echo "Servicos   : warmup-responder.service | warmup-responder-panel.service"
echo "============================================================"