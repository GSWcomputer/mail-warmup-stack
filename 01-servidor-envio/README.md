# Parte 1 — Servidor de E-mail (Envio e Aquecimento)

## Passo a passo do zero
1. Crie o registro `A` de `mail.seudominio.com` apontando para o IP da VPS.
2. Configure o `PTR` (rDNS) no painel da VPS apontando para `mail.seudominio.com`.
3. Rode o instalador como `root`:
   ```bash
   chmod +x setup-mail-vps.sh
   sudo bash ./setup-mail-vps.sh
cd ~/mail-warmup-stack
ls -la 02-servidor-resposta
cat <<'EOF' > ~/mail-warmup-stack/02-servidor-resposta/.env.example
IMAP_HOST=imap.exemplo.com
IMAP_PORT=993
IMAP_USER=resposta@exemplo.com
IMAP_PASS=troque_esta_senha
SMTP_HOST=smtp.exemplo.com
SMTP_PORT=587
REPLY_PROBABILITY=0.45
