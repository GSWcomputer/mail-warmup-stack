# Parte 2 — Servidor de Resposta de Aquecimento

Motor de engajamento (`worker.py`) responsável por:
- Conectar via IMAP nas contas seed configuradas.
- Resgatar mensagens das pastas de Spam/Junk para a INBOX.
- Marcar e-mails como lidos e enviar respostas automáticas via SMTP do próprio provedor (nunca pelo IP da VPS).

## Como usar
1. Copie `seeds.example.json` para `seeds.json` (fora do Git, ou mantendo credenciais fora do repositório) e configure as contas.
2. Defina as variáveis de ambiente (veja `.env.example`).
3. Execute `python3 worker.py` (ou use o serviço `systemd` descrito no `README.md` principal).
