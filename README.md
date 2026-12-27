# Mail Warm-up Stack

**Infraestrutura automatizada multi-domínio para servidores de e-mail, roteamento seletivo por reputação e aquecimento (warm-up) em duas camadas.**

Desenvolvido por **Gilliardson Severo Wanderley** (`GSWcomputer`), o projeto resolve um problema clássico de engenharia de entrega de e-mails (deliverability): manter reputação de IP e domínio em VPS Linux sem depender de painéis manuais frágeis, combinando entrega direta, relay seletivo para provedores restritivos e automação de engajamento.

## 1. O que e e para que serve

- **01-servidor-envio/**: VPS Linux (Debian/Ubuntu) com Postfix, Dovecot (2.3/2.4), OpenDKIM, Certbot multi-SAN, UFW, Fail2Ban, roteamento seletivo para Microsoft (SMTP2GO/Resend), workers systemd de warm-up duplo e painel web em :8088.
- **02-servidor-resposta/**: worker IMAP/SMTP para resgate de Spam/Junk, leitura e respostas encadeadas via SMTP do proprio provedor seed.

## 2. Beneficios e diferenciais de engenharia

- Isolamento de risco por provedor via transport_maps e relays dedicados.
- Assinatura DKIM RSA 2048 por dominio, sincronizacao DNS via API (com fallback em /root/dns-pendente-<dominio>.txt) e deteccao automatica de versao do Dovecot.
- Operacao segura: arquivos de configuracao em 0600, Basic Auth no painel, remocao automatica de bounces e bloqueio de envio direto com remetente externo gratuito.
- Escala modular de 1 a 5 dominios com unidades systemd parametrizadas.

## 3. Detalhes tecnicos da arquitetura

- Provisionamento idempotente com validacao IPv4/dominio, leitura via /dev/tty e limpeza temporaria via trap.
- Integracao com APIs SMTP2GO e Resend, alem de Dynadot (get_dns / set_dns2) com lotes para respeitar limites de URL.
- Motor warmup-worker.py com rampa diaria, jitter, pausa por erros consecutivos e fila de bounces (/root/bounces.txt).
- Painel server.py com diagnostico de portas, sockets, TLS, SPF/DKIM/DMARC/PTR/FCrDNS, DNSBL (Spamhaus ZEN, SpamCop, Barracuda) e acoes operacionais.

## 4. Instalacao rapida (do zero)

1. Publique A mail.<dominio> para o IPv4 da VPS e configure PTR (rDNS) para mail.<dominio>.
2. Na VPS: git clone https://github.com/GSWcomputer/mail-warmup-stack.git && cd mail-warmup-stack && sudo bash 01-servidor-envio/setup-mail-vps.sh
3. Para a Parte 2: copie 02-servidor-resposta/worker.py e seeds.example.json para /opt/mail-responder/, configure as seeds fora do Git e rode via systemd.

## 5. Limitacoes conhecidas e evolucao

- Em multi-dominio no mesmo IP, o PTR unico favorece envio direto no dominio principal e uso de relay nos demais.
- Recomenda-se proxy reverso TLS ou firewall por IP/VPN diante do painel :8088 em producao.
- Proximo passo de portifolio: adicionar shellcheck, testes unitarios de parser e diagrama SVG no repositorio.

---

## 👨‍💻 Sobre Mim

<table>
  <tr>
    <td width="160" align="center" valign="middle">
      <img src="assets/perfil.jpg" width="140" alt="Gilliardson Severo Wanderley" style="border-radius: 50%;" />
    </td>
    <td valign="middle">
      <h3>Gilliardson Severo Wanderley</h3>
      <strong>Administrador de Redes & Desenvolvedor Python</strong><br><br>
      Sou um desenvolvedor focado em transformar desafios complexos em ferramentas produtivas. Com background em Administração de Redes e Cybersecurity, aplico rigor técnico e boas práticas de arquitetura em cada linha de código.
      <br><br>
      📫 <strong>Conecte-se comigo:</strong><br>
      <a href="https://www.linkedin.com/in/gilliardson-swy">LinkedIn</a> •
      <a href="mailto:gilliardson.swy@gmail.com">gilliardson.swy@gmail.com</a>
      <br><br>
      <em>"Transformando linhas de código em produtividade financeira."</em>
    </td>
  </tr>
</table>
