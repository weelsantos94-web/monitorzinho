# Monitorzinho - auto-update pelo GitHub.
# Confere versao.json no repositorio; se houver versao nova, baixa so os
# arquivos listados, guarda backup da versao anterior e substitui.
# fotos.js nunca e tocado (fotos pessoais ficam so no notebook).
# Com -Loop, fica conferindo a cada 6 horas, escondido.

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

Conferir-Atualizacao
if ($Loop) {
    while ($true) {
        Start-Sleep -Seconds (6 * 60 * 60)
        Conferir-Atualizacao
    }
}
