# Monitorzinho Agente v1 — fora do PowerShell

Primeira entrega do upgrade pedido pelo Uéslei em 2026-12-29, com as
habilidades do Bastidor (Davi/Jhown) que ele aprovou: **agente de
verdade no PC, tempo real, configuração fora do código e descoberta
automática**. Sem PIN, por decisão dele (rede de casa aberta; nunca
expor a porta no roteador).

## O que é

Um programa C#/.NET 8 (Windows) que substitui o `servidor.ps1`
(PowerShell de uma thread só — a causa do delay dos botões e do
polling empilhado). Ele serve a **mesma** `descanso.html` e os
**mesmos** endpoints `/api/*` da v9.56, na mesma porta **8765**, da
mesma pasta onde o monitorzinho já mora. O tablet antigo não percebe
a troca; nenhum arquivo local (fotos, agenda, atalhos, mapa) se move.

## O que entrou nesta entrega

- **Servidor multithread**: cada pedido numa tarefa separada. Um
  pedido lento (clima, OBS) não trava mais os botões do ETS atrás dele.
- **Endpoints portados, mesmo JSON da v9.56**: `/api/musica` +
  comando (SMTC do Windows, capa, progresso, volume só do Spotify),
  `/api/pc` (CPU/RAM/rede/discos C, D e todos/bateria/ping/wifi —
  GPU vai `null` honesto, sem sensor confiável ainda), `/api/clima`
  e `/api/clima/tela` (Open-Meteo + plano B met.no), `/api/gaming`,
  `/api/ets` + `/api/ets/telemetria` (plugin SCS, trava de foco,
  comando expirado morre), `/api/mixer` (WASAPI por aplicativo),
  `/api/obs` (cenas/volume/mudo, sem ToggleStream), `/api/eventos`,
  `/api/creditos`, `/api/atalhos`, `/api/programas`, `/api/abrir`
  (só nome da lista local, nunca caminho), `/api/spotify/abrir`,
  `/api/mapa/status` + tiles, arquivos estáticos com a mesma lista
  de proibidos (dados locais nunca são servidos).
- **Tempo real (SSE)**: `GET /api/tempo-real` empurra música, gaming
  e telemetria ETS a cada 1s e PC a cada 3s. O agente injeta um
  cliente ES5 (`tempo-real.js`, servido por ele, sem alterar a
  página no disco) que guarda o estado em
  `window.MONITORZINHO_TEMPO_REAL` e dispara eventos
  `monitorzinho:musica` etc. Nenhuma tela depende dele ainda: é a
  ponte para aposentar o polling tela a tela, sem quebra.
- **Descoberta automática (mDNS)**: responde por
  `_monitorzinho._tcp.local` (PTR/SRV/TXT/A) sem dependência
  externa. O app atual ainda varre a sub-rede; o mDNS é para a
  próxima versão do app parar de depender de IP.
- **Configuração fora do código**: `config.json` ao lado do exe
  (criado na primeira abertura, migrando o `localizacao.txt` antigo):
  porta, nome, canais Twitch/YouTube, liga/desliga mDNS, latitude/
  longitude/lugar do clima. Fica fora do GitHub (`.gitignore`).
- **Bandeja do Windows**: ícone com abrir página, abrir pasta e
  sair. `--console` roda em janela para teste. Log em `agente.log`.
- **Sem pacotes NuGet**: só biblioteca padrão + WinRT do Windows.
  Build auditável, igual ao critério usado na auditoria do Bastidor.

## O que ainda NÃO entrou (honesto)

- **Assistente de voz**: continua o `voz.ps1` (System.Speech) por uma
  ponte explícita e desligável (`PonteVozPowerShell` no config).
  Migrar a voz e resolver o reconhecedor pt-BR é a próxima frente.
- **Auto-update do agente**: o modelo do monitorzinho (conferir a
  cada ~15 min, pacote completo, backup, rollback, nunca forçar)
  ainda não foi portado. Nesta entrega, trocar o exe é manual.
- **Tiles do mapa**: o agente serve os tiles existentes; gerar tiles
  novos continua no `gerar-tiles-mapa.ps1` se o `mapa.jpg` trocar.
- **GPU nos stats**: `null` até entrar leitura via PDH.
- **App do tablet usando mDNS/SSE**: o APK atual segue varrendo a
  rede e a página segue no polling; os dois funcionam com o agente.

## Como publicar (só com o ok do Uéslei)

Regra dele: dizer o que vai publicar e por quê antes, esperar o ok,
contar o resultado depois. Nada foi publicado ainda.

1. Copiar `agente/`, `.github/workflows/build-agente.yml`,
   `config.exemplo.json`, `.gitignore` e este README para o
   repositório `weelsantos94-web/monitorzinho` (código só; nenhum
   dado local — conferir o `.gitignore` antes do push).
2. Rodar o workflow **Build Monitorzinho Agente** na mão
   (workflow_dispatch) ou criar a tag `agente-v1.0.0` para gerar
   release com `MonitorzinhoAgente.exe` + `SHA256SUMS.txt`.
3. Conferir se o build passou. Se quebrar, corrigir no código —
   a VM da Mucia não tem dotnet, o primeiro build real é esse.

## Como testar no PC dele (só com o ok dele)

1. Baixar `MonitorzinhoAgente.exe` do artefato/release e conferir o
   SHA256 com o `SHA256SUMS.txt`.
2. Colocar o exe na pasta atual do monitorzinho (a mesma do
   `descanso.html`, `fotos.js`, `mapa-tiles/` etc). Não apagar nada.
3. Fechar o servidor antigo (processo `monitorzinho`/PowerShell) —
   os dois não podem ocupar a porta 8765 ao mesmo tempo. Se o agente
   abrir com o antigo rodando, ele avisa e não sobe.
4. Abrir o agente. Na primeira vez o Windows pode pedir liberação
   de rede (SmartScreen/firewall): é exe sem assinatura, igual ao
   Bastidor. A regra de firewall da porta 8765 já existe
   (`profile=any`, criada em 2026-12-29).
5. No tablet, fechar e abrir o app do monitorzinho. Ele deve achar
   o PC igual a antes e mostrar a mesma página.
6. Testar um item por vez: proteção de tela/fotos, Spotify
   (capa/controles/volume), clima, agenda, stats (discos C/D),
   mesa de som, Gaming → ETS (pontinho, velocímetro, luzes um nível
   por toque, delay dos botões), OBS se estiver aberto.
7. Conferir `http://IP-DO-PC:8765/api/agente` no navegador: deve
   responder `{"ok":true,"versao":"agente-1.0.0",...}`.

## Se der ruim (volta em 1 minuto)

Fechar o agente pela bandeja e abrir o monitorzinho antigo do jeito
de sempre. Nenhum arquivo local foi alterado pelo agente além de
criar `config.json` e `agente.log` (apagáveis). O PowerShell
continua na pasta como plano B até o agente provar que aguenta.

## Riscos conhecidos

- **Primeiro build ainda não rodou**: código escrito e revisado na
  VM sem dotnet; erro de compilação só aparece no GitHub Actions.
- **Exe sem assinatura**: SmartScreen vai estranhar na primeira vez.
- **SMTC/WASAPI/COM**: portados do que já funcionava via Add-Type,
  mas só o teste no PC dele prova capa do Spotify e mesa de som.
- **mDNS**: alguns roteadores bloqueiam multicast entre Wi-Fi e
  cabo; se não responder, o app atual continua achando por varredura.
- **Sem PIN**: qualquer aparelho no Wi-Fi de casa aperta botão —
  decisão dele, registrada. Nunca abrir a porta no roteador.
