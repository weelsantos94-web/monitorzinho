# Monitorzinho - auto-update pelo GitHub.
# Confere versao.json no repositorio; se houver versao nova, baixa os
# arquivos listados, confere a sintaxe dos .ps1 ANTES de trocar qualquer
# coisa, guarda backup da versao anterior e substitui.
# Se o servidor novo nao voltar a responder na porta 8765, restaura o
# backup e religa o servidor antigo (rollback), registrando tudo em
# atualizacao.log. Uma versao que falhou nao e tentada de novo (marcador
# atualizacao-falhou.txt); a proxima versao publicada tenta normalmente.
# fotos.js, rotina.js, localizacao.txt, album.txt e atalhos nunca sao
# tocados (ficam so no notebook).
# Com -Loop, fica conferindo a cada 15 minutos, escondido. So um loop
# por vez: os demais saem na hora (mutex).

param([switch]$Loop)

$Base = 'https://raw.githubusercontent.com/weelsantos94-web/monitorzinho/main'
$Pasta = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Pasta) { $Pasta = (Get-Location).Path }

function Registrar-Log([string]$Mensagem) {
    try {
        $log = Join-Path $Pasta 'atualizacao.log'
        Add-Content -Path $log -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $Mensagem)
    } catch {}
}

function Testar-SintaxePs([string]$Arquivo) {
    # Devolve $true se o PowerShell consegue ler o arquivo sem erro.
    try {
        $tokens = $null
        $erros = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile(
            $Arquivo, [ref]$tokens, [ref]$erros)
        return ($null -eq $erros -or $erros.Count -eq 0)
    } catch {
        return $false
    }
}

function Servidor-NoAr {
    # Pergunta de verdade na porta: manda um pedido HTTP minimo e
    # espera a resposta comecar com HTTP. Nao trava o servidor.
    $cliente = $null
    try {
        $cliente = New-Object System.Net.Sockets.TcpClient
        $conexao = $cliente.BeginConnect('127.0.0.1', 8765, $null, $null)
        if (-not $conexao.AsyncWaitHandle.WaitOne(2000)) { return $false }
        $cliente.EndConnect($conexao)
        $cliente.ReceiveTimeout = 3000
        $cliente.SendTimeout = 3000
        $stream = $cliente.GetStream()
        $pedido = [System.Text.Encoding]::ASCII.GetBytes(
            "GET /ping-monitorzinho HTTP/1.0`r`n`r`n")
        $stream.Write($pedido, 0, $pedido.Length)
        $buffer = New-Object byte[] 64
        $lidos = $stream.Read($buffer, 0, $buffer.Length)
        if ($lidos -le 0) { return $false }
        $resposta = [System.Text.Encoding]::ASCII.GetString($buffer, 0, $lidos)
        return $resposta.StartsWith('HTTP')
    } catch {
        return $false
    } finally {
        try { if ($null -ne $cliente) { $cliente.Close() } } catch {}
    }
}

function Esperar-Servidor([int]$Segundos) {
    for ($i = 0; $i -lt $Segundos; $i++) {
        if (Servidor-NoAr) { return $true }
        Start-Sleep -Seconds 1
    }
    return (Servidor-NoAr)
}

function Parar-Servidor {
    try {
        $conexoes = Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue
        foreach ($c in $conexoes) {
            Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

function Iniciar-Servidor {
    $exe = Join-Path $Pasta 'monitorzinho.exe'
    if (-not (Test-Path $exe)) {
        Copy-Item "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" $exe -Force
    }
    Start-Process $exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + (Join-Path $Pasta 'servidor.ps1') + '"')
}

function Conferir-Atualizacao {
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        $remoto = Invoke-RestMethod -Uri ($Base + '/versao.json?x=' + (Get-Date).Ticks) -TimeoutSec 15
        $arquivoLocal = Join-Path $Pasta 'versao-local.txt'
        $local = ''
        if (Test-Path $arquivoLocal) { $local = (Get-Content $arquivoLocal -Raw).Trim() }
        if ($remoto.versao -eq $local) { return }

        $arquivoFalha = Join-Path $Pasta 'atualizacao-falhou.txt'
        if (Test-Path $arquivoFalha) {
            $falhou = (Get-Content $arquivoFalha -Raw).Trim()
            if ($falhou -eq [string]$remoto.versao) { return }
        }

        Registrar-Log ('atualizacao encontrada: ' + $local + ' -> ' + $remoto.versao)
        $temp = Join-Path $env:TEMP ('monitorzinho-update-' + (Get-Date).Ticks)
        New-Item -ItemType Directory -Path $temp | Out-Null
        foreach ($nome in $remoto.arquivos) {
            if ($nome -eq 'fotos.js') { continue }
            $destino = Join-Path $temp $nome
            Invoke-WebRequest -Uri ($Base + '/' + $nome + '?x=' + (Get-Date).Ticks) -OutFile $destino -TimeoutSec 30
            if (-not (Test-Path $destino) -or (Get-Item $destino).Length -lt 100) {
                throw "download invalido: $nome"
            }
            if ($nome -like '*.ps1' -and -not (Testar-SintaxePs $destino)) {
                Registrar-Log ('atualizacao abortada: sintaxe quebrada em ' + $nome + ' (versao ' + $remoto.versao + '), servidor atual mantido')
                Set-Content -Path $arquivoFalha -Value $remoto.versao -Encoding ASCII
                Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
                return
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
        Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue

        if (-not $servidorMudou) {
            Set-Content -Path $arquivoLocal -Value $remoto.versao -Encoding ASCII
            Registrar-Log ('atualizado para ' + $remoto.versao + ' (sem reiniciar o servidor)')
            return
        }

        # Reinicia e CONFERE se voltou. Sem conferir, uma versao
        # quebrada deixava o tablet procurando o notebook pra sempre.
        Parar-Servidor
        Start-Sleep -Seconds 2
        Iniciar-Servidor
        if (-not (Esperar-Servidor 20)) {
            Registrar-Log 'servidor novo nao respondeu em 20s, tentando ligar de novo'
            Parar-Servidor
            Start-Sleep -Seconds 2
            Iniciar-Servidor
        }
        if (Esperar-Servidor 15) {
            Set-Content -Path $arquivoLocal -Value $remoto.versao -Encoding ASCII
            Remove-Item $arquivoFalha -Force -ErrorAction SilentlyContinue
            Registrar-Log ('atualizado para ' + $remoto.versao + ' e servidor respondendo na porta 8765')
            return
        }

        # Nao voltou: restaura o backup e religa o servidor antigo.
        Registrar-Log ('servidor da versao ' + $remoto.versao + ' nao voltou; restaurando backup da versao ' + $local)
        Parar-Servidor
        Start-Sleep -Seconds 2
        foreach ($nome in $remoto.arquivos) {
            if ($nome -eq 'fotos.js') { continue }
            $guardado = Join-Path $backup $nome
            if (Test-Path $guardado) { Copy-Item $guardado (Join-Path $Pasta $nome) -Force }
        }
        Set-Content -Path $arquivoLocal -Value $local -Encoding ASCII
        Set-Content -Path $arquivoFalha -Value $remoto.versao -Encoding ASCII
        Iniciar-Servidor
        if (Esperar-Servidor 20) {
            Registrar-Log 'backup restaurado e servidor antigo respondendo'
        } else {
            Registrar-Log 'backup restaurado, mas o servidor antigo tambem nao respondeu'
        }
    } catch {
        Registrar-Log ('erro ao conferir atualizacao: ' + $_.Exception.Message)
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

# So um loop do atualizador por vez. Cada inicio do servidor disparava
# um loop novo e eles se acumulavam, podendo brigar na atualizacao.
$script:MutexLoop = $null
if ($Loop) {
    $criouMutex = $false
    try {
        $script:MutexLoop = New-Object System.Threading.Mutex(
            $false, 'MonitorzinhoAtualizador', [ref]$criouMutex)
    } catch {}
    if (-not $criouMutex) { return }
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
