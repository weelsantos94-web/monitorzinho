# Monitorzinho - auto-update pelo GitHub.
# Confere versao.json no repositorio; se houver versao nova, baixa so os
# arquivos listados, guarda backup da versao anterior e substitui.
# fotos.js nunca e tocado (fotos pessoais ficam so no notebook).
# Com -Loop, fica conferindo a cada 15 minutos, escondido.

param([switch]$Loop)

$Base = 'https://raw.githubusercontent.com/weelsantos94-web/monitorzinho/main'
$Pasta = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Pasta) { $Pasta = (Get-Location).Path }

function Conferir-Atualizacao {
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        $remoto = Invoke-RestMethod -Uri ($Base + '/versao.json?x=' + (Get-Date).Ticks) -TimeoutSec 15
        $arquivoLocal = Join-Path $Pasta 'versao-local.txt'
        $local = ''
        if (Test-Path $arquivoLocal) { $local = (Get-Content $arquivoLocal -Raw).Trim() }
        if ($remoto.versao -eq $local) { return }

        $temp = Join-Path $env:TEMP ('monitorzinho-update-' + (Get-Date).Ticks)
        New-Item -ItemType Directory -Path $temp | Out-Null
        foreach ($nome in $remoto.arquivos) {
            if ($nome -eq 'fotos.js') { continue }
            $destino = Join-Path $temp $nome
            Invoke-WebRequest -Uri ($Base + '/' + $nome + '?x=' + (Get-Date).Ticks) -OutFile $destino -TimeoutSec 30
            if (-not (Test-Path $destino) -or (Get-Item $destino).Length -lt 100) {
                throw "download invalido: $nome"
            }
        }
        $backup = Join-Path $Pasta 'backup-anterior'
        if (Test-Path $backup) { Remove-Item $backup -Recurse -Force }
        New-Item -ItemType Directory -Path $backup | Out-Null
        $servidorMudou = $false
        foreach ($nome in $remoto.arquivos) {
            if ($nome -eq 'fotos.js') { continue }
            $atual = Join-Path $Pasta $nome
            if (Test-Path $atual) { Copy-Item $atual (Join-Path $backup $nome) -Force }
            Copy-Item (Join-Path $temp $nome) $atual -Force
            if ($nome -eq 'servidor.ps1') { $servidorMudou = $true }
        }
        Set-Content -Path $arquivoLocal -Value $remoto.versao -Encoding ASCII
        Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue

        if ($servidorMudou) {
            # reinicia o servidor escondido, como monitorzinho.exe
            try {
                $conexoes = Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue
                foreach ($c in $conexoes) { Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue }
            } catch {}
            Start-Sleep -Seconds 2
            $exe = Join-Path $Pasta 'monitorzinho.exe'
            if (-not (Test-Path $exe)) {
                Copy-Item "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" $exe -Force
            }
            Start-Process $exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + (Join-Path $Pasta 'servidor.ps1') + '"')
        }
    } catch {
        # sem internet ou erro qualquer: mantem a versao atual e tenta depois
    }
}


function Sincronizar-Fotos {
    # album.txt fica so no notebook: contem o link do album compartilhado.
    # Baixa a pagina do album, pega so as fotos (video tem a marca
    # 146008172 nos dados) e regrava fotos.js se algo mudou.
    try {
        $arqAlbum = Join-Path $Pasta 'album.txt'
        if (-not (Test-Path $arqAlbum)) { return }
        $link = (Get-Content $arqAlbum -Raw).Trim()
        if (-not $link) { return }
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        $html = (Invoke-WebRequest -Uri $link -TimeoutSec 30 -UseBasicParsing).Content
        $m = [regex]::Match($html, "key: 'ds:1'.*?data:(\[.*?\]), sideChannel", 'Singleline')
        if (-not $m.Success) { return }
        $dados = $m.Groups[1].Value | ConvertFrom-Json
        $urls = @()
        foreach ($item in $dados[1]) {
            try {
                $ehVideo = $false
                if ($item.Count -gt 9 -and $item[9]) {
                    if ($item[9].PSObject.Properties.Name -contains '146008172') { $ehVideo = $true }
                }
                if ($ehVideo) { continue }
                $u = [string]$item[1][0]
                if ($u -like 'https://lh3.googleusercontent.com/pw/*') {
                    $urls += ($u + '=w1280-h800')
                }
            } catch {}
            if ($urls.Count -ge 300) { break }
        }
        if ($urls.Count -lt 10) { return }
        $linhas = $urls | ForEach-Object { ' "' + $_ + '"' }
        $novo = "window.FOTOS = [`n" + ($linhas -join ",`n") + "`n];`n"
        $arqFotos = Join-Path $Pasta 'fotos.js'
        $atual = ''
        if (Test-Path $arqFotos) { $atual = Get-Content $arqFotos -Raw }
        if ($atual -ne $novo) {
            Set-Content -Path $arqFotos -Value $novo -Encoding ASCII
            $log = Join-Path $Pasta 'atualizacao.log'
            Add-Content -Path $log -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' fotos sincronizadas: ' + $urls.Count)
        }
    } catch {
        try {
            $log = Join-Path $Pasta 'atualizacao.log'
            Add-Content -Path $log -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' erro ao sincronizar fotos: ' + $_.Exception.Message)
        } catch {}
    }
}

Conferir-Atualizacao
Sincronizar-Fotos
if ($Loop) {
    while ($true) {
        Start-Sleep -Seconds (15 * 60)
        Conferir-Atualizacao
        Sincronizar-Fotos
    }
}
