#!/usr/bin/env python3
"""
Worker da Parte 2 (Servidor de Resposta de Aquecimento).
Conecta via IMAP nas contas seed configuradas, resgata mensagens da pasta
de Spam/Junk para a INBOX, marca como lidas e responde com probabilidade
configurável usando o SMTP do próprio provedor (nunca pelo IP da VPS).
"""

import email
from email.message import EmailMessage
import imaplib
import json
import os
import random
import smtplib
import ssl
import time

REPLIES = [
    "Recebido por aqui, tudo certo. Obrigado pelo envio!",
    "Confirmado, chegou normalmente na caixa de entrada.",
    "Perfeito, mensagem recebida. Seguimos falando.",
    "Obrigado pelo contato, tudo funcionando normalmente.",
]


def load_seeds(path):
    if not os.path.isfile(path):
        return []
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    return data if isinstance(data, list) else []


def send_smtp_reply(seed, sender_to, subject, reply_to_id):
    smtp_host = (seed.get("smtp_host") or "").strip()
    smtp_port = int(seed.get("smtp_port") or 587)
    addr = (seed.get("email") or "").strip().lower()
    password = (seed.get("imap_pass") or "").strip()
    if not smtp_host or not addr or not password:
        return

    dom = addr.split("@")[-1]
    re_subj = subject if subject.lower().startswith("re:") else f"Re: {subject}"

    msg = EmailMessage()
    msg["From"] = addr
    msg["To"] = sender_to
    msg["Subject"] = re_subj
    msg["Date"] = email.utils.formatdate(localtime=True)
    msg["Message-ID"] = email.utils.make_msgid(domain=dom)
    if reply_to_id:
        msg["In-Reply-To"] = reply_to_id
        msg["References"] = reply_to_id
    msg.set_content(f"{random.choice(REPLIES)}\n\n-- {addr}")

    ctx = ssl.create_default_context()
    with smtplib.SMTP(smtp_host, smtp_port, timeout=25) as srv:
        srv.ehlo()
        srv.starttls(context=ctx)
        srv.ehlo()
        srv.login(addr, password)
        srv.send_message(msg)


def process_seed(seed, reply_prob):
    addr = (seed.get("email") or "").strip().lower()
    imap_host = (seed.get("imap_host") or "").strip()
    imap_port = int(seed.get("imap_port") or 993)
    imap_pass = (seed.get("imap_pass") or "").strip()
    sender_filter = (seed.get("watch_from") or "").strip()

    if seed.get("enabled") is False or not addr or not imap_host or not imap_pass:
        return

    ctx = ssl.create_default_context()
    mail = imaplib.IMAP4_SSL(imap_host, imap_port, ssl_context=ctx)
    try:
        mail.login(addr, imap_pass)
        criteria = f'(FROM "{sender_filter}")' if sender_filter else "ALL"

        for spam_box in ("Spam", "Junk", "[Gmail]/Spam", "INBOX.Spam", "INBOX.Junk"):
            typ, _ = mail.select(f'"{spam_box}"')
            if typ != "OK":
                continue
            typ, data = mail.search(None, criteria)
            if typ == "OK" and data and data[0]:
                for num in data[0].split():
                    mail.copy(num, "INBOX")
                    mail.store(num, "+FLAGS", "\\Deleted")
                mail.expunge()

        typ, _ = mail.select("INBOX")
        if typ == "OK":
            search_crit = f'(UNSEEN FROM "{sender_filter}")' if sender_filter else "UNSEEN"
            typ, data = mail.search(None, search_crit)
            if typ == "OK" and data and data[0]:
                for num in data[0].split()[:5]:
                    _, msg_data = mail.fetch(num, "(RFC822)")
                    mail.store(num, "+FLAGS", "\\Seen")
                    if msg_data and msg_data[0] and random.random() <= reply_prob:
                        parsed = email.message_from_bytes(msg_data[0][1])
                        from_addr = email.utils.parseaddr(parsed.get("From", ""))[1]
                        subj = str(parsed.get("Subject", "Contato"))
                        msg_id = parsed.get("Message-ID")
                        if from_addr and seed.get("smtp_host"):
                            send_smtp_reply(seed, from_addr, subj, msg_id)
    finally:
        try:
            mail.logout()
        except Exception:
            pass


def main():
    seeds_path = os.getenv("SEEDS_FILE", "seeds.example.json")
    reply_prob = float(os.getenv("REPLY_PROBABILITY", "0.45"))
    interval = int(os.getenv("POLL_INTERVAL_SECONDS", "120"))

    while True:
        seeds = load_seeds(seeds_path)
        for seed in seeds:
            if isinstance(seed, dict):
                try:
                    process_seed(seed, reply_prob)
                except Exception as exc:
                    print(f"[warn] {seed.get('email')}: {exc}")
        time.sleep(max(30, interval))


if __name__ == "__main__":
    main()
