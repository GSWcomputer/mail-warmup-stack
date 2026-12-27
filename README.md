# Mail Warm-up Stack

Projeto dividido em duas partes para reutilizacao propria ou de seguidores:
- **01-servidor-envio**: Servidor de e-mail (Postfix, Dovecot, OpenDKIM, Certbot, UFW, Fail2Ban, warm-up duplo e painel web).
- **02-servidor-resposta**: Servidor de resposta de aquecimento (IMAP/SMTP de engajamento e resgate).

## Instalacao rapida em outra VPS

1. Clonar o repositorio:
   `git clone [https://github.com/GSWcomputer/mail-warmup-stack.git](https://github.com/GSWcomputer/mail-warmup-stack.git) && cd mail-warmup-stack`

2. Parte 1 — Servidor de envio e aquecimento:
   `sudo bash 01-servidor-envio/setup-mail-vps.sh`

3. Parte 2 — Servidor de resposta com systemd:
   Copiar `02-servidor-resposta/worker.py` e `02-servidor-resposta/seeds.example.json` para `/opt/mail-responder/`, configurar `/etc/systemd/system/mail-responder.service` e ativar com `systemctl daemon-reload && systemctl enable --now mail-responder.service`.
