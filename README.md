# Monitorzinho

Mini monitor multifunção num Galaxy Tab A6 antigo: tela de descanso estilo
Echo Show (fotos, relógio, clima, próximo compromisso, Spotify) e tela
inicial estilo Alexa (calendário, Spotify, hora e clima).

O notebook roda `servidor.ps1` (PowerShell, sem instalar nada) e serve a
tela na rede local; o tablet exibe via APK próprio. As atualizações chegam
sozinhas: o notebook confere `versao.json` neste repositório e baixa só os
arquivos que mudaram. Fotos pessoais não ficam aqui.
