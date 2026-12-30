# Monitorzinho - servidor para o notebook (Windows), sem instalar nada.
# Usa apenas o PowerShell que ja vem no Windows:
#   1. Serve descanso.html e fotos.js na rede local (porta 8765).
#   2. GET  /api/musica          -> estado do Spotify (aberto/tocando/faixa)
#   3. POST /api/musica/comando  -> {"comando":"play|anterior|proxima"}
# A faixa atual vem da sessao de midia do Windows (SMTC); se ela falhar,
# cai para o titulo da janela do Spotify. Os comandos apertam as teclas
# de midia do Windows, e so sao enviados com o Spotify aberto.
# Sem senha: use somente no Wi-Fi de casa, nunca exponha a porta no roteador.

param([int]$Porta = 8765)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$Pasta = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Pasta) { $Pasta = (Get-Location).Path }
$PastaCompleta = [System.IO.Path]::GetFullPath($Pasta)
# Tela de clima Echo Show (v9.48): modulo separado, sem segredos.
try { . (Join-Path $Pasta 'clima.ps1') } catch {}

function Registrar-Log([string]$Mensagem) {
    # O servidor roda escondido: sem log, uma morte silenciosa nao
    # deixa rastro nenhum pra diagnosticar depois.
    try {
        Add-Content -Path (Join-Path $Pasta 'atualizacao.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' servidor: ' + $Mensagem)
    } catch {}
}

$ExtensoesPermitidas = @('.html', '.htm', '.js', '.css', '.json',
    '.jpg', '.jpeg', '.png', '.gif', '.webp', '.svg', '.ico',
    '.mp3', '.ogg', '.wav')

$script:CacheQuando = [DateTime]::MinValue
$script:CacheEstado = $null
$script:WinRtPronto = $false
$script:UltimaFaixa = $null
$script:AsTaskGeneric = $null

# ---------------------------------------------------------------------------
# Teclas de midia do Windows
# ---------------------------------------------------------------------------
try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MonitorzinhoTeclas {
    [DllImport("user32.dll")]
    public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint uCode, uint uMapType);
}
"@
} catch {}

function Apertar-TeclaMidia([int]$Codigo) {
    # KEYEVENTF_EXTENDEDKEY = 1, KEYEVENTF_KEYUP = 2
    [MonitorzinhoTeclas]::keybd_event([byte]$Codigo, 0, 1, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 50
    [MonitorzinhoTeclas]::keybd_event([byte]$Codigo, 0, 3, [UIntPtr]::Zero)
}

# ---------------------------------------------------------------------------
# Sessao de midia do Windows (SMTC via WinRT)
# ---------------------------------------------------------------------------
function Inicializar-WinRt {
    if ($script:WinRtPronto) { return $true }
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $script:AsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() |
            Where-Object {
                $_.Name -eq 'AsTask' -and
                $_.GetParameters().Count -eq 1 -and
                $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
            })[0]
        [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime] | Out-Null
        [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType=WindowsRuntime] | Out-Null
        $script:WinRtPronto = $true
        return $true
    } catch {
        return $false
    }
}

function Aguardar-WinRt($Operacao, $Tipo) {
    $metodo = $script:AsTaskGeneric.MakeGenericMethod($Tipo)
    $tarefa = $metodo.Invoke($null, @($Operacao))
    if (-not $tarefa.Wait(5000)) { throw 'tempo esgotado na sessao de midia' }
    return $tarefa.Result
}

function Faixa-ViaWinRt {
    if (-not (Inicializar-WinRt)) { return $null }
    try {
        $gerenciador = Aguardar-WinRt (
            [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()
        ) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])

        $sessao = $null
        foreach ($candidata in $gerenciador.GetSessions()) {
            if ($candidata.SourceAppUserModelId -match 'spotify') {
                $sessao = $candidata
                break
            }
        }
        if ($null -eq $sessao) { return $null }

        $props = Aguardar-WinRt ($sessao.TryGetMediaPropertiesAsync()) (
            [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties]
        )
        # PlaybackStatus: 4 = Playing, 5 = Paused
        $status = [int]$sessao.GetPlaybackInfo().PlaybackStatus
        $artista = [string]$props.Artist
        if (-not $artista) { $artista = [string]$props.AlbumArtist }
        $musica = [string]$props.Title
        # Progresso SMTC: posicao corrigida pelo tempo desde a leitura.
        $posicao = $null; $duracao = $null
        try {
            $tempo = $sessao.GetTimelineProperties()
            if ($null -ne $tempo -and $tempo.EndTime.TotalSeconds -gt 0) {
                $duracao = [int][math]::Round($tempo.EndTime.TotalSeconds)
                $pos = $tempo.Position.TotalSeconds
                if ($status -eq 4) {
                    $pos += ([DateTimeOffset]::Now - $tempo.LastUpdatedTime).TotalSeconds
                }
                if ($pos -lt 0) { $pos = 0 }
                if ($pos -gt $duracao) { $pos = $duracao }
                $posicao = [int][math]::Round($pos)
            }
        } catch {}
        return @{
            aberto  = $true
            tocando = ($status -eq 4)
            musica  = $musica
            artista = $artista
            capa    = (Capa-ViaWinRt $props)
            posicao = $posicao
            duracao = $duracao
        }
    } catch {
        return $null
    }
}


function Capa-ViaWinRt($props) {
    try {
        if ($null -eq $props.Thumbnail) { return '' }
        $fluxo = Aguardar-WinRt ($props.Thumbnail.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
        $tamanho = [uint32]$fluxo.Size
        if ($tamanho -eq 0 -or $tamanho -gt 600000) { return '' }
        $leitor = New-Object Windows.Storage.Streams.DataReader($fluxo)
        $null = Aguardar-WinRt ($leitor.LoadAsync($tamanho)) ([uint32])
        $bytes = New-Object byte[] $tamanho
        $leitor.ReadBytes($bytes)
        return 'data:image/jpeg;base64,' + [Convert]::ToBase64String($bytes)
    } catch { return '' }
}

function Estado-Musica {
    $fechado = @{
        aberto = $false; tocando = $false
        musica = ''; artista = ''; capa = ''
        posicao = $null; duracao = $null
    }

    $agora = Get-Date
    if ($null -ne $script:CacheEstado -and
        ($agora - $script:CacheQuando).TotalSeconds -lt 2) {
        return $script:CacheEstado
    }

    $processos = @(Get-Process -Name Spotify -ErrorAction SilentlyContinue)
    if ($processos.Count -eq 0) {
        $script:UltimaFaixa = $null
        $estado = $fechado
    } else {
        $estado = Faixa-ViaWinRt
        if ($null -eq $estado) {
            # Plano B: titulo da janela. Tocando: "Artista - Musica".
            # Pausado: volta para "Spotify Premium" e a faixa some.
            $titulo = ''
            foreach ($processo in $processos) {
                if ($processo.MainWindowTitle) {
                    $titulo = [string]$processo.MainWindowTitle
                    break
                }
            }
            if ($titulo -in @('', 'Spotify', 'Spotify Premium', 'Spotify Free')) {
                $estado = @{
                    aberto = $true; tocando = $false
                    musica = ''; artista = ''; capa = ''; posicao = $null; duracao = $null
                }
            } elseif ($titulo -match '^(.*?) - (.+)$') {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $Matches[2].Trim()
                    artista = $Matches[1].Trim()
                    capa = ''; posicao = $null; duracao = $null
                }
            } else {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $titulo; artista = ''; capa = ''; posicao = $null; duracao = $null
                }
            }
        }
    }

    # Pausado nao perde a faixa: titulo vazio/generico nunca sobrescreve
    # a ultima faixa valida (musica, artista, capa, progresso).
    if ($estado.aberto) {
        $valida = $estado.musica -and $estado.musica -notin @('Spotify','Spotify Premium','Spotify Free','Pausado')
        if ($valida) {
            if (-not $estado.capa -and $script:UltimaFaixa -and
                $script:UltimaFaixa.musica -eq $estado.musica) {
                $estado.capa = $script:UltimaFaixa.capa
            }
            $script:UltimaFaixa = @{
                musica = $estado.musica; artista = $estado.artista
                capa = $estado.capa; posicao = $estado.posicao
                duracao = $estado.duracao
            }
        } elseif ($script:UltimaFaixa) {
            $estado.musica = $script:UltimaFaixa.musica
            $estado.artista = $script:UltimaFaixa.artista
            $estado.capa = $script:UltimaFaixa.capa
            if ($null -eq $estado.posicao) { $estado.posicao = $script:UltimaFaixa.posicao }
            if ($null -eq $estado.duracao) { $estado.duracao = $script:UltimaFaixa.duracao }
        } else {
            $estado.musica = 'Spotify'
        }
    }

    $script:CacheQuando = Get-Date
    $script:CacheEstado = $estado
    return $estado
}


function Comando-ViaWinRt([string]$Comando) {
    if (-not (Inicializar-WinRt)) { return $false }
    try {
        $gerenciador = Aguardar-WinRt (
            [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()
        ) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
        $sessao = $null
        foreach ($candidata in $gerenciador.GetSessions()) {
            if ($candidata.SourceAppUserModelId -match 'spotify') { $sessao = $candidata; break }
        }
        if ($null -eq $sessao) { return $false }
        $operacao = $null
        if ($Comando -eq 'play') {
            $statusAtual = [int]$sessao.GetPlaybackInfo().PlaybackStatus
            if ($statusAtual -eq 4) { $operacao = $sessao.TryPauseAsync() }
            else { $operacao = $sessao.TryPlayAsync() }
        }
        elseif ($Comando -eq 'proxima') { $operacao = $sessao.TrySkipNextAsync() }
        elseif ($Comando -eq 'anterior') { $operacao = $sessao.TrySkipPreviousAsync() }
        else { return $false }
        return [bool](Aguardar-WinRt $operacao ([bool]))
    } catch { return $false }
}



# Volume so do Spotify: mexe na sessao de audio do processo Spotify
# (mixer do Windows), sem tocar no volume geral do PC.
$script:VolumeSpotifyPronto = $false
function Preparar-VolumeSpotify {
    if ($script:VolumeSpotifyPronto) { return $true }
    try {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Diagnostics;

[Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}
[Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceCollection {
    int GetCount(out uint count);
    int Item(uint index, out IMMDevice device);
}
[Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice {
    int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
        [MarshalAs(UnmanagedType.IUnknown)] out object iface);
}
[Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionManager2 {
    int GetAudioSessionControl(IntPtr sessionGuid, int streamFlags, out IntPtr control);
    int GetSimpleAudioVolume(IntPtr sessionGuid, int streamFlags, out IntPtr volume);
    int GetSessionEnumerator(out IAudioSessionEnumerator enumerator);
}
[Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionEnumerator {
    int GetCount(out int count);
    int GetSession(int index, out IAudioSessionControl session);
}
[Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionControl {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr ctx);
    int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string path, IntPtr ctx);
    int GetGroupingParam(out Guid param);
    int SetGroupingParam(ref Guid param, IntPtr ctx);
    int RegisterAudioSessionNotification(IntPtr client);
    int UnregisterAudioSessionNotification(IntPtr client);
}
[Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionControl2 {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string name);
    int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string name, IntPtr ctx);
    int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string path);
    int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string path, IntPtr ctx);
    int GetGroupingParam(out Guid param);
    int SetGroupingParam(ref Guid param, IntPtr ctx);
    int RegisterAudioSessionNotification(IntPtr client);
    int UnregisterAudioSessionNotification(IntPtr client);
    int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string id);
    int GetProcessId(out uint pid);
    int IsSystemSoundsSession();
    int SetDuckingPreference(bool optOut);
}
[Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface ISimpleAudioVolume {
    int SetMasterVolume(float level, IntPtr ctx);
    int GetMasterVolume(out float level);
    int SetMute(bool mute, IntPtr ctx);
    int GetMute(out bool mute);
}
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
class MMDeviceEnumeratorComObject { }

public static class VolumeDoSpotify {
    public static bool Ajustar(float delta) {
        var enumerador = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
        IMMDeviceCollection dispositivos;
        if (enumerador.EnumAudioEndpoints(0, 1, out dispositivos) != 0) return false;
        uint totalDispositivos;
        dispositivos.GetCount(out totalDispositivos);
        bool mexeu = false;
        float alvo = 0f; bool alvoDefinido = false;
        for (uint d = 0; d < totalDispositivos; d++) {
            IMMDevice dispositivo;
            if (dispositivos.Item(d, out dispositivo) != 0) continue;
            Guid iid = typeof(IAudioSessionManager2).GUID;
            object obj;
            if (dispositivo.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0) continue;
            var gerente = (IAudioSessionManager2)obj;
            IAudioSessionEnumerator sessoes;
            if (gerente.GetSessionEnumerator(out sessoes) != 0) continue;
            int total;
            sessoes.GetCount(out total);
            for (int i = 0; i < total; i++) {
                IAudioSessionControl sessao;
                if (sessoes.GetSession(i, out sessao) != 0) continue;
                var sessao2 = sessao as IAudioSessionControl2;
                if (sessao2 == null) continue;
                uint pid;
                if (sessao2.GetProcessId(out pid) != 0 || pid == 0) continue;
                string nome;
                try { nome = Process.GetProcessById((int)pid).ProcessName; }
                catch { continue; }
                if (!nome.Equals("Spotify", StringComparison.OrdinalIgnoreCase)) continue;
                var volume = sessao as ISimpleAudioVolume;
                if (volume == null) continue;
                float atual;
                if (volume.GetMasterVolume(out atual) != 0) continue;
                // Mesmo alvo em TODAS as sessoes/saidas: delta por sessao
                // fazia cada saida divergir (volume bugado).
                if (!alvoDefinido) {
                    alvo = atual + delta;
                    if (alvo < 0f) alvo = 0f;
                    if (alvo > 1f) alvo = 1f;
                    alvoDefinido = true;
                }
                volume.SetMute(false, IntPtr.Zero);
                if (volume.SetMasterVolume(alvo, IntPtr.Zero) == 0) mexeu = true;
            }
        }
        return mexeu;
    }

    // Mesa de som (v9.51): mesmo loop, sem filtro de processo.
    public static string Listar() {
        var sb = new System.Text.StringBuilder();
        var vistos = new System.Collections.Generic.HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var enumerador = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
        IMMDeviceCollection dispositivos;
        if (enumerador.EnumAudioEndpoints(0, 1, out dispositivos) != 0) return "";
        uint totalDispositivos; dispositivos.GetCount(out totalDispositivos);
        for (uint d = 0; d < totalDispositivos; d++) {
            IMMDevice dispositivo;
            if (dispositivos.Item(d, out dispositivo) != 0) continue;
            Guid iid = typeof(IAudioSessionManager2).GUID; object obj;
            if (dispositivo.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0) continue;
            var gerente = (IAudioSessionManager2)obj;
            IAudioSessionEnumerator sessoes;
            if (gerente.GetSessionEnumerator(out sessoes) != 0) continue;
            int total; sessoes.GetCount(out total);
            for (int i = 0; i < total; i++) {
                IAudioSessionControl sessao;
                if (sessoes.GetSession(i, out sessao) != 0) continue;
                var sessao2 = sessao as IAudioSessionControl2;
                if (sessao2 == null) continue;
                if (sessao2.IsSystemSoundsSession() == 0) continue;
                uint pid;
                if (sessao2.GetProcessId(out pid) != 0 || pid == 0) continue;
                string nome;
                try { nome = Process.GetProcessById((int)pid).ProcessName; } catch { continue; }
                if (vistos.Contains(nome)) continue;
                var volume = sessao as ISimpleAudioVolume;
                if (volume == null) continue;
                float atual; bool mudo;
                if (volume.GetMasterVolume(out atual) != 0) continue;
                volume.GetMute(out mudo);
                vistos.Add(nome);
                sb.Append(nome).Append('|')
                  .Append(atual.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture))
                  .Append('|').Append(mudo ? "1" : "0").Append('\n');
            }
        }
        return sb.ToString();
    }
    // mudoFlag: -1 nao mexe, 0 desmuta, 1 muta. nivel <0 nao mexe no volume.
    public static bool Definir(string processo, float nivel, int mudoFlag) {
        if (nivel > 1f) nivel = 1f;
        var enumerador = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
        IMMDeviceCollection dispositivos;
        if (enumerador.EnumAudioEndpoints(0, 1, out dispositivos) != 0) return false;
        uint totalDispositivos; dispositivos.GetCount(out totalDispositivos);
        bool mexeu = false;
        for (uint d = 0; d < totalDispositivos; d++) {
            IMMDevice dispositivo;
            if (dispositivos.Item(d, out dispositivo) != 0) continue;
            Guid iid = typeof(IAudioSessionManager2).GUID; object obj;
            if (dispositivo.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0) continue;
            var gerente = (IAudioSessionManager2)obj;
            IAudioSessionEnumerator sessoes;
            if (gerente.GetSessionEnumerator(out sessoes) != 0) continue;
            int total; sessoes.GetCount(out total);
            for (int i = 0; i < total; i++) {
                IAudioSessionControl sessao;
                if (sessoes.GetSession(i, out sessao) != 0) continue;
                var sessao2 = sessao as IAudioSessionControl2;
                if (sessao2 == null) continue;
                if (sessao2.IsSystemSoundsSession() == 0) continue;
                uint pid;
                if (sessao2.GetProcessId(out pid) != 0 || pid == 0) continue;
                string nome;
                try { nome = Process.GetProcessById((int)pid).ProcessName; } catch { continue; }
                if (!nome.Equals(processo, StringComparison.OrdinalIgnoreCase)) continue;
                var volume = sessao as ISimpleAudioVolume;
                if (volume == null) continue;
                if (mudoFlag >= 0 && volume.SetMute(mudoFlag == 1, IntPtr.Zero) == 0) mexeu = true;
                if (nivel >= 0f && volume.SetMasterVolume(nivel, IntPtr.Zero) == 0) mexeu = true;
            }
        }
        return mexeu;
    }
}
"@
        $script:VolumeSpotifyPronto = $true
        return $true
    } catch {
        try { Add-Content -Path (Join-Path $Pasta 'atualizacao.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' volume preparo erro: ' + $_.Exception.Message) } catch {}
        return $false
    }
}

function Ajustar-VolumeSpotify([float]$Delta) {
    try {
        if (-not (Preparar-VolumeSpotify)) {
            try { Add-Content -Path (Join-Path $Pasta 'atualizacao.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' volume: nao consegui preparar o mixer') } catch {}
            return $false
        }
        $ok = [VolumeDoSpotify]::Ajustar($Delta)
        if (-not $ok) {
            try { Add-Content -Path (Join-Path $Pasta 'atualizacao.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' volume: sessao do Spotify nao encontrada no mixer') } catch {}
        }
        return $ok
    } catch {
        try { Add-Content -Path (Join-Path $Pasta 'atualizacao.log') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm') + ' volume erro: ' + $_.Exception.Message) } catch {}
        return $false
    }
}

function Executar-Comando([string]$Comando) {
    $codigos = @{
        'play'     = 0xB3
        'anterior' = 0xB1
        'proxima'  = 0xB0
        'volmais'  = 0xAF
        'volmenos' = 0xAE
    }
    if (-not $codigos.ContainsKey($Comando)) {
        return @{ ok = $false; mensagem = 'comando desconhecido' }
    }
    $processos = @(Get-Process -Name Spotify -ErrorAction SilentlyContinue)
    if ($processos.Count -eq 0) {
        return @{ ok = $false; mensagem = 'Spotify nao esta aberto' }
    }
    try {
        if ($Comando -eq 'volmais') {
            if (-not (Ajustar-VolumeSpotify 0.1)) {
                return @{ ok = $false; mensagem = 'nao achei o volume do Spotify' }
            }
        } elseif ($Comando -eq 'volmenos') {
            if (-not (Ajustar-VolumeSpotify -0.1)) {
                return @{ ok = $false; mensagem = 'nao achei o volume do Spotify' }
            }
        } elseif (-not (Comando-ViaWinRt $Comando)) {
            Apertar-TeclaMidia $codigos[$Comando]
        }
    } catch {
        return @{ ok = $false; mensagem = 'falha ao enviar a tecla de midia' }
    }
    $script:CacheEstado = $null
    $script:CacheQuando = [DateTime]::MinValue
    return @{ ok = $true; mensagem = 'ok' }
}

# ---------------------------------------------------------------------------
# Servidor HTTP simples (TcpListener, sem precisar de administrador)
# ---------------------------------------------------------------------------
function Enviar-Resposta($Stream, [int]$Codigo, [string]$Tipo, [byte[]]$Corpo, [string]$Extras) {
    $textos = @{
        200 = 'OK'; 302 = 'Found'; 400 = 'Bad Request'
        404 = 'Not Found'; 409 = 'Conflict'; 500 = 'Internal Server Error'
    }
    $texto = $textos[$Codigo]
    if (-not $texto) { $texto = 'OK' }
    if ($null -eq $Corpo) { $Corpo = [byte[]]@() }

    $cabecalho = "HTTP/1.1 $Codigo $texto`r`n" +
        "Content-Type: $Tipo`r`n" +
        "Content-Length: $($Corpo.Length)`r`n" +
        "Cache-Control: no-cache`r`n" +
        "Connection: close`r`n"
    if ($Extras) { $cabecalho += $Extras }
    $cabecalho += "`r`n"

    $bytesCabecalho = [System.Text.Encoding]::ASCII.GetBytes($cabecalho)
    $Stream.Write($bytesCabecalho, 0, $bytesCabecalho.Length)
    if ($Corpo.Length -gt 0) {
        $Stream.Write($Corpo, 0, $Corpo.Length)
    }
    $Stream.Flush()
}

function Enviar-Json($Stream, [int]$Codigo, $Dados) {
    $json = $Dados | ConvertTo-Json -Compress -Depth 4
    $corpo = [System.Text.Encoding]::UTF8.GetBytes($json)
    Enviar-Resposta $Stream $Codigo 'application/json; charset=utf-8' $corpo ''
}

function Ler-Pedido($Stream) {
    # Le o cabecalho byte a byte ate a linha em branco (pedidos sao pequenos).
    $memoria = New-Object System.IO.MemoryStream
    $ultimos = ''
    while ($memoria.Length -lt 16384) {
        $byte = $Stream.ReadByte()
        if ($byte -lt 0) { break }
        $memoria.WriteByte([byte]$byte)
        $ultimos += [char]$byte
        if ($ultimos.Length -gt 4) {
            $ultimos = $ultimos.Substring($ultimos.Length - 4)
        }
        if ($ultimos -eq "`r`n`r`n") { break }
    }
    if ($memoria.Length -eq 0) { return $null }

    $texto = [System.Text.Encoding]::ASCII.GetString($memoria.ToArray())
    $linhas = $texto -split "`r`n"
    $partes = $linhas[0] -split ' '
    if ($partes.Count -lt 2) { return $null }

    $cabecalhos = @{}
    foreach ($linha in $linhas[1..($linhas.Count - 1)]) {
        $pos = $linha.IndexOf(':')
        if ($pos -gt 0) {
            $nome = $linha.Substring(0, $pos).Trim().ToLower()
            $cabecalhos[$nome] = $linha.Substring($pos + 1).Trim()
        }
    }

    $corpo = ''
    $tamanho = 0
    if ($cabecalhos.ContainsKey('content-length')) {
        [int]::TryParse($cabecalhos['content-length'], [ref]$tamanho) | Out-Null
    }
    if ($tamanho -gt 0 -and $tamanho -le 65536) {
        $buffer = New-Object byte[] $tamanho
        $lidos = 0
        while ($lidos -lt $tamanho) {
            $n = $Stream.Read($buffer, $lidos, $tamanho - $lidos)
            if ($n -le 0) { break }
            $lidos += $n
        }
        $corpo = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $lidos)
    }

    return @{
        Metodo = $partes[0].ToUpper()
        Caminho = ($partes[1] -split '\?')[0]
        Corpo = $corpo
    }
}


# ---------------------------------------------------------------------------
# Clima de Sao Paulo (Open-Meteo, gratis e sem chave; cache de 5 min)
# ---------------------------------------------------------------------------
$script:ClimaQuando = [DateTime]::MinValue
$script:ClimaCache = $null
function Local-DoClima {
    # localizacao.txt fica so no notebook (nunca vai pro GitHub):
    # linha 1 latitude, linha 2 longitude, linha 3 nome do lugar
    try {
        $arq = Join-Path $Pasta 'localizacao.txt'
        if (Test-Path $arq) {
            $linhas = @(Get-Content $arq)
            if ($linhas.Count -ge 2) {
                return @{ lat = $linhas[0].Trim(); lon = $linhas[1].Trim();
                          nome = $(if ($linhas.Count -ge 3) { $linhas[2].Trim() } else { 'Sao Paulo' }) }
            }
        }
    } catch {}
    return @{ lat = '-23.55'; lon = '-46.63'; nome = 'Sao Paulo' }
}
function Estado-Clima {
    if ($script:ClimaCache -and ((Get-Date) - $script:ClimaQuando).TotalMinutes -lt 5) {
        return $script:ClimaCache
    }
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
        $local = Local-DoClima
        $url = 'https://api.open-meteo.com/v1/forecast?latitude=' + $local.lat + '&longitude=' + $local.lon + '&current=temperature_2m,weather_code,precipitation,rain,showers&hourly=precipitation_probability&daily=temperature_2m_max,temperature_2m_min&timezone=America%2FSao_Paulo&forecast_days=2'
        $r = Invoke-RestMethod -Uri $url -TimeoutSec 8
        $codigo = [int]$r.current.weather_code
        $descricao = 'Ceu limpo'
        if ($codigo -ge 1 -and $codigo -le 3) { $descricao = 'Parcialmente nublado' }
        elseif ($codigo -eq 45 -or $codigo -eq 48) { $descricao = 'Neblina' }
        elseif ($codigo -ge 51 -and $codigo -le 57) { $descricao = 'Garoa' }
        elseif ($codigo -ge 61 -and $codigo -le 67) { $descricao = 'Chuva' }
        elseif ($codigo -ge 80 -and $codigo -le 82) { $descricao = 'Pancadas de chuva' }
        elseif ($codigo -ge 95) { $descricao = 'Tempestade' }
        # chuva de verdade agora manda na descricao (o codigo sozinho
        # as vezes diz garoa enquanto cai o mundo)
        try {
            $mmAgora = [double]$r.current.precipitation
            if ($mmAgora -ge 2.5) { $descricao = 'Chuva forte' }
            elseif ($mmAgora -ge 0.5) { $descricao = 'Chuva' }
            elseif ($mmAgora -gt 0 -and $descricao -notlike '*huva*' -and $descricao -ne 'Tempestade') { $descricao = 'Garoa' }
        } catch {}
        $chuva = ''
        try {
            $agora = Get-Date
            for ($i = 0; $i -lt $r.hourly.time.Count; $i++) {
                $hora = [DateTime]::Parse($r.hourly.time[$i])
                if ($hora -gt $agora -and $hora -lt $agora.AddHours(12) -and
                    [int]$r.hourly.precipitation_probability[$i] -ge 60) {
                    $chuva = 'as ' + $hora.ToString('HH') + 'h (' + $r.hourly.precipitation_probability[$i] + '%)'
                    break
                }
            }
        } catch {}
        $script:ClimaCache = @{
            temp = [double]$r.current.temperature_2m
            descricao = $descricao
            maxima = [double]$r.daily.temperature_2m_max[0]
            minima = [double]$r.daily.temperature_2m_min[0]
            chuva = $chuva
            lugar = $local.nome
        }
        $script:ClimaQuando = Get-Date
        return $script:ClimaCache
    } catch {

    # Plano B: met.no (se a Open-Meteo limitar ou cair)
    try {
        $cab = @{ 'User-Agent' = 'monitorzinho/1.0 (uso domestico)' }
        $r2 = Invoke-RestMethod -Uri ('https://api.met.no/weatherapi/locationforecast/2.0/compact?lat=' + (Local-DoClima).lat + '&lon=' + (Local-DoClima).lon) -Headers $cab -TimeoutSec 8
        $serie = $r2.properties.timeseries
        $tempAgora = [double]$serie[0].data.instant.details.air_temperature
        $max = $tempAgora; $min = $tempAgora; $chuva2 = ''
        $limite = (Get-Date).ToUniversalTime().AddHours(24)
        foreach ($ponto in $serie) {
            $quando = [DateTime]::Parse($ponto.time).ToUniversalTime()
            if ($quando -gt $limite) { break }
            $t = [double]$ponto.data.instant.details.air_temperature
            if ($t -gt $max) { $max = $t }
            if ($t -lt $min) { $min = $t }
            if (-not $chuva2 -and $ponto.data.next_1_hours -and
                [double]$ponto.data.next_1_hours.details.precipitation_amount -ge 0.5) {
                $chuva2 = 'as ' + $quando.ToLocalTime().ToString('HH') + 'h'
            }
        }
        $simbolo = ''
        try { $simbolo = [string]$serie[0].data.next_1_hours.summary.symbol_code } catch {}
        $descricao2 = 'Parcialmente nublado'
        if ($simbolo -like 'clearsky*') { $descricao2 = 'Ceu limpo' }
        elseif ($simbolo -like '*thunder*') { $descricao2 = 'Tempestade' }
        elseif ($simbolo -like '*rain*') { $descricao2 = 'Chuva' }
        elseif ($simbolo -like 'cloudy*') { $descricao2 = 'Nublado' }
        elseif ($simbolo -like 'fog*') { $descricao2 = 'Neblina' }
        $script:ClimaCache = @{ temp = $tempAgora; descricao = $descricao2; maxima = $max; minima = $min; chuva = $chuva2; lugar = (Local-DoClima).nome }
        $script:ClimaQuando = Get-Date
        return $script:ClimaCache
    } catch {}
        if ($script:ClimaCache) { return $script:ClimaCache }
        return @{ temp = $null; descricao = ''; maxima = $null; minima = $null; chuva = '' }
    }
}

# Central do PC: stats e abertura de programas da lista local (atalhos.json)
# v9.50: rapidos (cpu/ram/gpu/rede) cache 2,5s alinhado ao polling de 3s;
# lentos (discos/bateria/wifi/ligadoHoras/ping) cache 60s.
$script:PcCache = $null
$script:PcCacheQuando = [DateTime]::MinValue
$script:PcLento = $null
$script:PcLentoQuando = [DateTime]::MinValue
$script:RedeAnterior = $null
$script:RedeQuando = [DateTime]::MinValue
function Estado-Pc {
    $agoraPc = Get-Date
    if ($script:PcCache -and ($agoraPc - $script:PcCacheQuando).TotalSeconds -lt 2.5) {
        return $script:PcCache
    }
    $cpu = $null; $ramUsada = $null; $ramTotal = $null; $gpu = $null
    $redeDown = $null; $redeUp = $null; $ligadoHoras = $null
    try {
        $proc = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        if ($null -ne $proc.LoadPercentage) { $cpu = [int]$proc.LoadPercentage }
    } catch {}
    try {
        # Uma leitura so do OperatingSystem: RAM e tempo ligado juntos.
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $ramTotal = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
        $ramUsada = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 1)
        $ligadoHoras = [math]::Round(($agoraPc - $os.LastBootUpTime).TotalHours, 1)
    } catch {}
    try {
        $amostras = (Get-Counter '\GPU Engine(*engtype_3D)\Utilization Percentage' -ErrorAction Stop).CounterSamples
        $soma = ($amostras | Measure-Object -Property CookedValue -Sum).Sum
        if ($null -ne $soma) { $gpu = [int][math]::Min(100, [math]::Round($soma)) }
    } catch {}
    try {
        $stats = Get-NetAdapterStatistics -ErrorAction Stop |
            Where-Object { $_.ReceivedBytes -gt 0 }
        $recebido = ($stats | Measure-Object -Property ReceivedBytes -Sum).Sum
        $enviado = ($stats | Measure-Object -Property SentBytes -Sum).Sum
        if ($script:RedeAnterior -and ($agoraPc - $script:RedeQuando).TotalSeconds -gt 0) {
            $seg = ($agoraPc - $script:RedeQuando).TotalSeconds
            $redeDown = [math]::Round((($recebido - $script:RedeAnterior[0]) * 8 / $seg) / 1MB, 1)
            $redeUp = [math]::Round((($enviado - $script:RedeAnterior[1]) * 8 / $seg) / 1MB, 1)
            if ($redeDown -lt 0) { $redeDown = 0 }
            if ($redeUp -lt 0) { $redeUp = 0 }
        }
        $script:RedeAnterior = @($recebido, $enviado)
        $script:RedeQuando = $agoraPc
    } catch {}
    if (-not $script:PcLento -or ($agoraPc - $script:PcLentoQuando).TotalSeconds -ge 60) {
        $ping = $null; $bateria = $null; $wifi = $null; $discos = @()
        try {
            $pinger = New-Object System.Net.NetworkInformation.Ping
            $resposta = $pinger.Send('1.1.1.1', 300)
            if ($resposta.Status -eq 'Success') { $ping = [int]$resposta.RoundtripTime }
            $pinger.Dispose()
        } catch {}
        try {
            $bat = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
            if ($bat -and $null -ne $bat.EstimatedChargeRemaining) {
                $bateria = [int]$bat.EstimatedChargeRemaining
            }
        } catch {}
        try {
            foreach ($ld in (Get-CimInstance Win32_LogicalDisk -ErrorAction Stop | Where-Object { $_.Size -gt 0 })) {
                $discos += @{ letra = ([string]$ld.DeviceID).TrimEnd(':'); livre = [math]::Round($ld.FreeSpace / 1GB); total = [math]::Round($ld.Size / 1GB) }
            }
        } catch {}
        try {
            $saida = (netsh wlan show interfaces) -join "`n"
            if ($saida -match '(\d+)%') { $wifi = [int]$Matches[1] }
        } catch {}
        $script:PcLento = @{
            ping = $ping; bateria = $bateria; wifi = $wifi; discos = $discos
            ligadoHoras = $ligadoHoras
        }
        $script:PcLentoQuando = $agoraPc
    }
    $lento = $script:PcLento
    $script:PcCache = @{
        cpu = $cpu; ramUsada = $ramUsada; ramTotal = $ramTotal; gpu = $gpu
        redeDown = $redeDown; redeUp = $redeUp
        ping = $lento.ping; bateria = $lento.bateria
        discoLivre = $null; discoTotal = $null; discos = $lento.discos
        ligadoHoras = $(if ($null -ne $ligadoHoras) { $ligadoHoras } else { $lento.ligadoHoras })
        wifi = $lento.wifi
    }
    $script:PcCacheQuando = $agoraPc
    return $script:PcCache
}

function Abrir-Atalho([string]$Nome) {
    $arquivo = Join-Path $Pasta 'atalhos.json'
    if (-not (Test-Path -LiteralPath $arquivo)) {
        return @{ ok = $false; mensagem = 'sem atalhos.json no notebook' }
    }
    try {
        $lista = Get-Content -LiteralPath $arquivo -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($grupo in $lista.grupos) {
            foreach ($item in $grupo.itens) {
                if (([string]$item.nome) -eq $Nome) {
                    $alvo = [string]$item.alvo
                    if (-not $alvo) { return @{ ok = $false; mensagem = 'atalho sem alvo' } }
                    Start-Process -FilePath $alvo -ErrorAction Stop
                    return @{ ok = $true; mensagem = 'abrindo ' + $Nome }
                }
            }
        }
        return @{ ok = $false; mensagem = 'atalho nao encontrado' }
    } catch {
        return @{ ok = $false; mensagem = 'nao consegui abrir' }
    }
}

# Configurador de atalhos: lista programas do Menu Iniciar/area de trabalho
# e salva a grade escolhida em atalhos.json + atalhos.js (so no notebook).
function Programas-Instalados {
    $pastas = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
        [Environment]::GetFolderPath('Desktop'),
        (Join-Path $env:PUBLIC 'Desktop')
    )
    $vistos = @{}
    $lista = @()
    foreach ($pasta in $pastas) {
        if (-not (Test-Path -LiteralPath $pasta)) { continue }
        Get-ChildItem -LiteralPath $pasta -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue |
            ForEach-Object {
                $nome = $_.BaseName
                if ($nome -match 'desinstalar|uninstall|ajuda|help|readme') { return }
                if (-not $vistos.ContainsKey($nome.ToLower())) {
                    $vistos[$nome.ToLower()] = $true
                    $lista += @{ nome = $nome; alvo = $_.FullName }
                }
            }
    }
    return @($lista | Sort-Object { $_.nome })
}

function Ler-Atalhos {
    $arquivo = Join-Path $Pasta 'atalhos.json'
    if (Test-Path -LiteralPath $arquivo) {
        try {
            return (Get-Content -LiteralPath $arquivo -Raw -Encoding UTF8 | ConvertFrom-Json)
        } catch {}
    }
    return @{ grupos = @(
        @{ nome = 'Live'; itens = @() },
        @{ nome = 'Jogos'; itens = @() },
        @{ nome = 'Trabalho'; itens = @() },
        @{ nome = 'Pastas'; itens = @() },
        @{ nome = 'Ferramentas'; itens = @() }
    ) }
}

function Salvar-Atalhos($Dados) {
    try {
        $json = $Dados | ConvertTo-Json -Depth 6
        Set-Content -LiteralPath (Join-Path $Pasta 'atalhos.json') -Value $json -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $Pasta 'atalhos.js') `
            -Value ('window.ATALHOS_LOCAL = ' + $json + ';') -Encoding UTF8
        return @{ ok = $true; mensagem = 'atalhos salvos' }
    } catch {
        return @{ ok = $false; mensagem = 'nao consegui salvar' }
    }
}


# ---------------------------------------------------------------------------
# v9.51: creditos, voz, mixer, ETS2, abrir Spotify, tiles do mapa
# ---------------------------------------------------------------------------
function Garantir-Creditos {
    $arqJson = Join-Path $Pasta 'creditos.json'
    if (-not (Test-Path -LiteralPath $arqJson)) {
        try {
            $semente = [ordered]@{
                mucia  = [ordered]@{ percentual = 20; fonte = 'manual'; atualizado = '2026-12-27'; reset = '03/01 12:27' }
                gemini = [ordered]@{ percentual = $null; fonte = 'sem leitura'; atualizado = $null; reset = $null }
                claude = [ordered]@{ percentual = $null; fonte = 'sem leitura'; atualizado = $null; reset = $null }
            }
            # creditos.txt antigo, se existir, manda no valor da Mucia.
            $arqTxt = Join-Path $Pasta 'creditos.txt'
            if (Test-Path -LiteralPath $arqTxt) {
                try { $semente.mucia.percentual = [int](Get-Content $arqTxt -Raw).Trim() } catch {}
            }
            Set-Content -LiteralPath $arqJson -Value ($semente | ConvertTo-Json -Depth 4) -Encoding UTF8
        } catch {}
    }
    return $arqJson
}
function Ler-Creditos {
    $arqJson = Garantir-Creditos
    $ias = @{
        mucia  = @{ percentual = $null; fonte = 'sem leitura'; atualizado = $null; reset = $null }
        gemini = @{ percentual = $null; fonte = 'sem leitura'; atualizado = $null; reset = $null }
        claude = @{ percentual = $null; fonte = 'sem leitura'; atualizado = $null; reset = $null }
    }
    try {
        $dados = Get-Content -LiteralPath $arqJson -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($nome in @('mucia','gemini','claude')) {
            $item = $dados.$nome
            if ($item) {
                if ($null -ne $item.percentual) { $ias[$nome].percentual = [int]$item.percentual }
                if ($item.fonte) { $ias[$nome].fonte = [string]$item.fonte }
                if ($item.atualizado) { $ias[$nome].atualizado = [string]$item.atualizado }
                if ($item.reset) { $ias[$nome].reset = [string]$item.reset }
            }
        }
    } catch {}
    return $ias
}
function Salvar-Credito($Dados) {
    try {
        $ia = ([string]$Dados.ia).Trim().ToLower()
        if ($ia -notin @('mucia','gemini','claude')) { return @{ ok = $false; mensagem = 'ia desconhecida' } }
        $arqJson = Garantir-Creditos
        $atual = Get-Content -LiteralPath $arqJson -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $Dados.percentual) {
            $pct = [int]$Dados.percentual
            if ($pct -lt 0) { $pct = 0 }; if ($pct -gt 100) { $pct = 100 }
            $atual.$ia.percentual = $pct
        }
        $atual.$ia.fonte = 'manual'
        $atual.$ia.atualizado = (Get-Date -Format 'yyyy-MM-dd')
        if ($Dados.reset) { $atual.$ia.reset = [string]$Dados.reset }
        Set-Content -LiteralPath $arqJson -Value ($atual | ConvertTo-Json -Depth 4) -Encoding UTF8
        return @{ ok = $true; mensagem = 'credito atualizado' }
    } catch { return @{ ok = $false; mensagem = 'nao consegui salvar' } }
}

$script:VozOuvindoAte = [DateTime]::MinValue
function Gravar-VozStatus($Estado, $Mensagem, $Acao, $Tela) {
    try {
        $obj = [ordered]@{ estado = $Estado; mensagem = $Mensagem; acao = $Acao; tela = $Tela
                           quando = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
        Set-Content -LiteralPath (Join-Path $Pasta 'voz-status.json') `
            -Value ($obj | ConvertTo-Json) -Encoding UTF8
    } catch {}
}
function Iniciar-Voz {
    if ((Get-Date) -lt $script:VozOuvindoAte) {
        return @{ ok = $false; mensagem = 'ja estou ouvindo' }
    }
    $scriptVoz = Join-Path $Pasta 'voz.ps1'
    if (-not (Test-Path -LiteralPath $scriptVoz)) {
        Gravar-VozStatus 'erro' 'voz.ps1 nao esta na pasta do monitorzinho' $null $null
        return @{ ok = $false; mensagem = 'voz.ps1 ausente' }
    }
    Gravar-VozStatus 'ouvindo' 'fala ai' $null $null
    $script:VozOuvindoAte = (Get-Date).AddSeconds(15)
    try {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList `
            '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $scriptVoz + '"'),'-Porta',$Porta
        return @{ ok = $true; mensagem = 'ouvindo' }
    } catch {
        $script:VozOuvindoAte = [DateTime]::MinValue
        Gravar-VozStatus 'erro' 'nao consegui iniciar a escuta' $null $null
        return @{ ok = $false; mensagem = 'nao consegui iniciar a escuta' }
    }
}
function Ler-VozStatus {
    $arq = Join-Path $Pasta 'voz-status.json'
    if (Test-Path -LiteralPath $arq) {
        try { return (Get-Content -LiteralPath $arq -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {}
    }
    return @{ estado = 'pronto'; mensagem = 'toca e fala um comando'; acao = $null; tela = $null }
}

function Estado-Mixer {
    $sessoes = @()
    try {
        if (Preparar-VolumeSpotify) {
            $texto = [VolumeDoSpotify]::Listar()
            foreach ($linha in ($texto -split "`n")) {
                $partes = $linha.Trim() -split '\|'
                if ($partes.Count -eq 3 -and $partes[0]) {
                    $sessoes += @{ processo = $partes[0]
                                   volume = [double]::Parse($partes[1], [System.Globalization.CultureInfo]::InvariantCulture)
                                   mudo = ($partes[2] -eq '1') }
                }
            }
        }
    } catch {}
    return @{ sessoes = @($sessoes) }
}
function Definir-Mixer($Dados) {
    try {
        $processo = ([string]$Dados.processo).Trim()
        if (-not $processo) { return @{ ok = $false; mensagem = 'sem processo' } }
        # Whitelist implicita: so processo com sessao ativa agora.
        $ativos = @((Estado-Mixer).sessoes | ForEach-Object { $_.processo })
        if ($processo -notin $ativos) { return @{ ok = $false; mensagem = 'app nao esta tocando' } }
        $nivel = -1.0; $mudoFlag = -1
        if ($null -ne $Dados.volume) {
            $nivel = [double]$Dados.volume
            if ($nivel -lt 0) { $nivel = 0 }; if ($nivel -gt 1) { $nivel = 1 }
        }
        if ($null -ne $Dados.mudo) { $mudoFlag = $(if ($Dados.mudo) { 1 } else { 0 }) }
        if (-not (Preparar-VolumeSpotify)) { return @{ ok = $false; mensagem = 'mixer indisponivel' } }
        $ok = [VolumeDoSpotify]::Definir($processo, [float]$nivel, [int]$mudoFlag)
        return @{ ok = [bool]$ok; mensagem = $(if ($ok) { 'ok' } else { 'nao mexeu' }) }
    } catch { return @{ ok = $false; mensagem = 'falha no mixer' } }
}

# ETS2: tabela acao->VK ajustavel em ets.json local (fora do GitHub).
# Padroes do jogo; se ele remapeou pro G29, edita o ets.json sem nova versao.
$script:EtsTabelaCache = $null
$script:EtsTabelaMtime = [datetime]::MinValue
function Tabela-Ets {
    $arqCache = Join-Path $Pasta 'ets.json'
    if ($script:EtsTabelaCache -and (Test-Path -LiteralPath $arqCache)) {
        $mt = (Get-Item -LiteralPath $arqCache).LastWriteTimeUtc
        if ($mt -eq $script:EtsTabelaMtime) { return $script:EtsTabelaCache }
    }
    # Teclas padrao ETS2 (VK). Tela principal usa motor..camera8; o resto
    # ja fica pronto pras proximas telas ETS. Setas/retarder usam VK de
    # pontuacao US ([ ] ; '): em teclado ABNT podem cair em outra tecla -
    # se nao responder, ajustar o codigo no ets.json local.
    $padrao = [ordered]@{
        motor = 0x45; freio = 0x20; luzes = 0x4C; farol = 0x4B
        limpador = 0x50; buzina = 0x48; reboque = 0x54; camera = 0x39
        setaE = 0xDB; setaD = 0xDD; alerta = 0x46; giroflex = 0x4F
        piloto = 0x43; freioMotor = 0x42; retarderMais = 0xBA; retarderMenos = 0xDE
        eixo = 0x55; diferencial = 0x56; mapa = 0x4D; painel = 0x49; ativar = 0x0D
        camera1 = 0x31; camera2 = 0x32; camera3 = 0x33; camera4 = 0x34
        camera5 = 0x35; camera6 = 0x36; camera7 = 0x37; camera8 = 0x38
    }
    $arq = Join-Path $Pasta 'ets.json'
    if (-not (Test-Path -LiteralPath $arq)) {
        try { Set-Content -LiteralPath $arq -Value ($padrao | ConvertTo-Json) -Encoding UTF8 } catch {}
        $script:EtsTabelaCache = $padrao
        try { $script:EtsTabelaMtime = (Get-Item -LiteralPath $arq).LastWriteTimeUtc } catch {}
        return $padrao
    }
    try {
        $dados = Get-Content -LiteralPath $arq -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($chave in @($padrao.Keys)) {
            if ($null -ne $dados.$chave) { $padrao[$chave] = [int]$dados.$chave }
        }
    } catch {}
    try { Set-Content -LiteralPath $arq -Value ($padrao | ConvertTo-Json) -Encoding UTF8 } catch {}
    if ($padrao['camera'] -eq 0x43) {
        $padrao['camera'] = 0x39
        try { Set-Content -LiteralPath $arq -Value ($padrao | ConvertTo-Json) -Encoding UTF8 } catch {}
    }
    $script:EtsTabelaCache = $padrao
    try { $script:EtsTabelaMtime = (Get-Item -LiteralPath $arq).LastWriteTimeUtc } catch {}
    return $padrao
}
try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MonitorzinhoFoco {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
}
"@
} catch {}
$script:FocoPidCache = [uint32]0
$script:FocoNomeCache = ''
function Ets-EmFoco {
    try {
        $hwnd = [MonitorzinhoFoco]::GetForegroundWindow()
        if ($hwnd -eq [IntPtr]::Zero) { return $false }
        $pidFoco = [uint32]0
        [void][MonitorzinhoFoco]::GetWindowThreadProcessId($hwnd, [ref]$pidFoco)
        if ($pidFoco -eq 0) { return $false }
        # Get-Process a cada leitura de telemetria pesava no caminho quente:
        # so consulta de novo quando o processo em foco muda.
        if ($pidFoco -ne $script:FocoPidCache) {
            $proc = Get-Process -Id $pidFoco -ErrorAction SilentlyContinue
            $script:FocoPidCache = $pidFoco
            $script:FocoNomeCache = if ($null -ne $proc) { [string]$proc.ProcessName } else { '' }
        }
        return ($script:FocoNomeCache -eq 'eurotrucks2')
    } catch { return $false }
}
function Apertar-Tecla([int]$Codigo) {
    $scan = [byte][MonitorzinhoTeclas]::MapVirtualKey([uint32]$Codigo, 0)
    [MonitorzinhoTeclas]::keybd_event([byte]$Codigo, $scan, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 180
    [MonitorzinhoTeclas]::keybd_event([byte]$Codigo, $scan, 2, [UIntPtr]::Zero)
}
function Executar-Ets([string]$Acao, $EnviadoEm = 0) {
    $tabela = Tabela-Ets
    if (-not $tabela.Contains($Acao)) { return @{ ok = $false; mensagem = 'acao desconhecida' } }
    # Comando velho (ficou na fila da rede/servidor) morre: nunca executa depois.
    try {
        $envMs = [int64]$EnviadoEm
        if ($envMs -gt 0) {
            $agoraMs = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
            if (($agoraMs - $envMs) -gt 1500 -or ($envMs - $agoraMs) -gt 60000) {
                return @{ ok = $false; mensagem = 'comando expirado, descartado'; foco = [bool](Ets-EmFoco) }
            }
        }
    } catch {}
    if (-not (Ets-EmFoco)) {
        return @{ ok = $false; mensagem = 'ETS2 nao esta em foco no PC'; foco = $false }
    }
    try {
        Apertar-Tecla ([int]$tabela[$Acao])
        return @{ ok = $true; mensagem = 'ok'; foco = $true }
    } catch { return @{ ok = $false; mensagem = 'falha ao apertar a tecla'; foco = $true } }
}

# Telemetria ETS2 via plugin RenCloud/scs-sdk-plugin V.1.12.1 (rev 12).
# MMF Local\SCSTelemetry, layout scsTelemetryMap_t do header oficial
# scs-telemetry-common.hpp; offsets derivados das zonas ancoradas do header.
$script:EtsTeleCache = $null
$script:EtsTeleQuando = [DateTime]::MinValue
$script:EtsMmfPronto = $false
$script:EtsErroUltimo = ''
$script:EtsTxtCache = $null
$script:EtsTxtQuando = [DateTime]::MinValue
function Registrar-EtsErro($texto) {
    # Log local (fora do GitHub), so quando o motivo muda, pra nao encher o disco.
    if ($texto -eq $script:EtsErroUltimo) { return }
    $script:EtsErroUltimo = $texto
    try {
        $linha = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $texto + "`r`n"
        [System.IO.File]::AppendAllText((Join-Path $Pasta 'ets-erro.txt'), $linha)
    } catch {}
}
function Ler-TelemetriaEts {
    $agora = Get-Date
    if ($script:EtsTeleCache -and ($agora - $script:EtsTeleQuando).TotalMilliseconds -lt 80) {
        return $script:EtsTeleCache
    }
    $foco = $false; try { $foco = [bool](Ets-EmFoco) } catch {}
    $resultado = @{ ativo = $false; foco = $foco; jogoRodando = $false }
    $b = $null; $ultimoErro = $null; $nomeUsado = ''
    try {
        if (-not $script:EtsMmfPronto) {
            # Uma vez so: se o tipo ja existe (assembly ja carregado), nao
            # chamar Add-Type de novo - era o "Nao e possivel adicionar o
            # tipo. O assembly..." vazando na tela.
            if (-not ('System.IO.MemoryMappedFiles.MemoryMappedFile' -as [type])) {
                try { Add-Type -AssemblyName System.IO.MemoryMappedFiles -ErrorAction Stop }
                catch {
                    if (-not ('System.IO.MemoryMappedFiles.MemoryMappedFile' -as [type])) {
                        try { Add-Type -AssemblyName System.Core -ErrorAction Stop } catch {}
                    }
                }
            }
            if ('System.IO.MemoryMappedFiles.MemoryMappedFile' -as [type]) {
                $script:EtsMmfPronto = $true
            } else { throw 'leitor de telemetria nao carregou' }
        }
        # OpenExisting(nome) pede leitura+ESCRITA e o plugin pode negar (erro
        # lendo telemetria). Pedir so leitura. Tentar variantes de nome.
        foreach ($nome in @('Local\SCSTelemetry', 'SCSTelemetry')) {
            try {
                $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($nome, [System.IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
                try {
                    # Ler so o necessario (maior offset usado: reboque 6080).
                    $view = $mmf.CreateViewAccessor(0, 6144, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
                    try {
                        $b = New-Object byte[] 6144
                        [void]$view.ReadArray(0, $b, 0, 6144)
                    } finally { $view.Dispose() }
                } finally { $mmf.Dispose() }
                $nomeUsado = $nome; $ultimoErro = $null; break
            } catch { $ultimoErro = $_; $b = $null }
        }
        if ($null -eq $b) { throw $ultimoErro }
        $resultado['jogoRodando'] = $true
        $rev = [BitConverter]::ToUInt32($b, 40)
        if ($b[0] -eq 0) {
            $resultado['motivo'] = 'plugin carregado, mas SDK inativo'
            $resultado['detalhe'] = 'aceite o aviso de recursos avancados do SDK ao abrir o jogo'
            Registrar-EtsErro ('sdkActive=0 rev=' + $rev + ' nome=' + $nomeUsado)
        } elseif ($rev -ne 12) {
            $resultado['motivo'] = 'revisao do plugin incompativel'
            $resultado['detalhe'] = ('revisao lida ' + $rev + ', esperada 12')
            Registrar-EtsErro ('rev=' + $rev + ' nome=' + $nomeUsado)
        } else {
            $f = { param($o) [BitConverter]::ToSingle($b, $o) }
            # wear* (1036..1052) e 0..1 no header rev12. Valor fora disso
            # (NaN/infinito/>1) e leitura invalida: exclui, nao vira 100%.
            $desgaste = [ordered]@{}
            $dano = $null
            foreach ($par in @(@('motor',1036),@('transmissao',1040),@('cabine',1044),@('chassi',1048),@('rodas',1052))) {
                $v = & $f $par[1]
                if ([float]::IsNaN($v) -or [float]::IsInfinity($v) -or $v -lt 0 -or $v -gt 1) {
                    $desgaste[$par[0]] = $null
                } else {
                    $desgaste[$par[0]] = [Math]::Round($v, 3)
                    if ($null -eq $dano -or $v -gt $dano) { $dano = $v }
                }
            }
            # Textos mudam raramente: reler so a cada 5s, fora do caminho quente.
            if (-not $script:EtsTxtCache -or ($agora - $script:EtsTxtQuando).TotalSeconds -ge 5) {
                $txt = { param($o)
                    $fim = $o; while ($fim -lt ($o + 64) -and $b[$fim] -ne 0) { $fim++ }
                    if ($fim -eq $o) { '' } else { [System.Text.Encoding]::UTF8.GetString($b, $o, $fim - $o) }
                }
                $script:EtsTxtCache = @{
                    caminhao = (((& $txt 2364) + ' ' + (& $txt 2492)).Trim())
                    carga = (& $txt 2620); destino = (& $txt 2748)
                }
                $script:EtsTxtQuando = $agora
            }
            $resultado = @{
                ativo = $true; foco = $foco; jogoRodando = $true; pausado = ($b[4] -ne 0)
                velocidadeKmh = [Math]::Round((& $f 948) * 3.6, 1)
                # speedLimit (truck_f, offset 1068 no header rev12): limite
                # da via em m/s. 0/NaN/fora da faixa = sem limite publicado
                # (fora de estrada, cidade sem placa): null, tela mostra --.
                limiteKmh = $( $lim = & $f 1068; if ([float]::IsNaN($lim) -or [float]::IsInfinity($lim) -or $lim -le 0 -or $lim -gt 55) { $null } else { [Math]::Round($lim * 3.6, 0) } )
                rpm = [Math]::Round((& $f 952), 0); rpmMax = [Math]::Round((& $f 740), 0)
                marcha = [BitConverter]::ToInt32($b, 508)
                combustivel = [Math]::Round((& $f 1000), 1); combustivelCap = [Math]::Round((& $f 704), 1)
                motor = ($b[1576] -ne 0); eletrica = ($b[1575] -ne 0); freio = ($b[1566] -ne 0)
                luzes = (($b[1582] -ne 0) -or ($b[1583] -ne 0)); farolAlto = ($b[1584] -ne 0)
                lanterna = ($b[1582] -ne 0); farolBaixo = ($b[1583] -ne 0)
                luzNivel = $(if ($b[1584] -ne 0) { 3 } elseif ($b[1583] -ne 0) { 2 } elseif ($b[1582] -ne 0) { 1 } else { 0 })
                setaEsq = ($b[1580] -ne 0); setaDir = ($b[1581] -ne 0)
                limpador = ($b[1577] -ne 0); reboque = ($b[6080] -ne 0)
                dano = $(if ($null -eq $dano) { $null } else { [Math]::Round($dano, 3) })
                desgaste = $desgaste
                caminhao = $script:EtsTxtCache.caminhao
                carga = $script:EtsTxtCache.carga; destino = $script:EtsTxtCache.destino
                posX = [Math]::Round([BitConverter]::ToDouble($b, 2200), 1)
                posZ = [Math]::Round([BitConverter]::ToDouble($b, 2216), 1)
            }
            $script:EtsErroUltimo = ''
        }
    } catch {
        $exc = $_.Exception
        while ($exc.InnerException) { $exc = $exc.InnerException }
        $tipo = $exc.GetType().Name
        $jogo = $null; try { $jogo = Get-Process -Name 'eurotrucks2' -ErrorAction SilentlyContinue } catch {}
        $resultado['jogoRodando'] = [bool]($null -ne $jogo)
        if ($tipo -match 'FileNotFound|DirectoryNotFound') {
            $resultado['motivo'] = if ($resultado.jogoRodando) { 'jogo aberto, plugin nao publicou telemetria' } else { 'jogo fechado' }
            $resultado['detalhe'] = 'memoria SCSTelemetry nao existe: plugin nao carregou ou SDK nao aceito'
        } else {
            $resultado['motivo'] = 'erro lendo telemetria'
            # Tela recebe so mensagem curta e honesta; detalhe tecnico
            # completo vai pro ets-erro.txt (Registrar-EtsErro abaixo).
            $resultado['detalhe'] = 'leitor de telemetria falhou no notebook'
        }
        Registrar-EtsErro ($tipo + ': ' + [string]$exc.Message + ' | jogoRodando=' + $resultado.jogoRodando)
    }
    $script:EtsTeleCache = $resultado
    $script:EtsTeleQuando = $agora
    return $resultado
}

function Abrir-Spotify {
    # 1) atalho da whitelist dele, se existir; 2) instalacao padrao conhecida.
    $tentativa = Abrir-Atalho 'Spotify'
    if ($tentativa.ok) { return $tentativa }
    $candidatos = @(
        (Join-Path $env:APPDATA 'Spotify\Spotify.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\Spotify.exe')
    )
    foreach ($exe in $candidatos) {
        if (Test-Path -LiteralPath $exe) {
            try { Start-Process -FilePath $exe -ErrorAction Stop
                  return @{ ok = $true; mensagem = 'abrindo o Spotify' } } catch {}
        }
    }
    try { Start-Process 'spotify:' -ErrorAction Stop
          return @{ ok = $true; mensagem = 'abrindo o Spotify' } } catch {}
    return @{ ok = $false; mensagem = 'nao achei o Spotify no notebook' }
}

$script:TilesDisparado = $false
function Garantir-TilesMapa {
    $meta = Join-Path $Pasta 'mapa-tiles\meta.json'
    if (Test-Path -LiteralPath $meta) { return 'pronto' }
    $mapa = Join-Path $Pasta 'mapa.jpg'
    $gerador = Join-Path $Pasta 'gerar-tiles-mapa.ps1'
    if (-not (Test-Path -LiteralPath $mapa)) { return 'sem-mapa' }
    if (-not $script:TilesDisparado -and (Test-Path -LiteralPath $gerador)) {
        $script:TilesDisparado = $true
        try {
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList `
                '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $gerador + '"')
            Registrar-Log 'gerando tiles do mapa a partir do mapa.jpg'
        } catch {}
    }
    return 'gerando'
}

# --- Gaming (v9.52): deteccao de jogos rodando ---
function Config-Gaming {
    $padrao = [ordered]@{
        soulframe = @('Soulframe','SoulframeClient','Soulframe-Win64-Shipping')
        ets = @('eurotrucks2')
        gtaTitulos = @('Grand Theft Auto','GTA VI','GTA 6','Xbox Cloud Gaming')
    }
    $arq = Join-Path $Pasta 'gaming.json'
    if (-not (Test-Path -LiteralPath $arq)) {
        try { Set-Content -LiteralPath $arq -Value ($padrao | ConvertTo-Json) -Encoding UTF8 } catch {}
        $script:EtsTabelaCache = $padrao
        try { $script:EtsTabelaMtime = (Get-Item -LiteralPath $arq).LastWriteTimeUtc } catch {}
        return $padrao
    }
    try {
        $d = Get-Content -LiteralPath $arq -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @('soulframe','ets','gtaTitulos')) {
            if ($d.$k) { $padrao[$k] = @($d.$k) }
        }
    } catch {}
    return $padrao
}
function Estado-Gaming {
    $cfg = Config-Gaming
    $procs = @(Get-Process -ErrorAction SilentlyContinue)
    $nomes = @($procs | ForEach-Object { $_.ProcessName })
    $titulos = @($procs | Where-Object { $_.MainWindowTitle } | ForEach-Object { $_.MainWindowTitle })
    $soul = $false; foreach ($n in $cfg.soulframe) { if ($n -in $nomes) { $soul = $true } }
    $ets = $false; foreach ($n in $cfg.ets) { if ($n -in $nomes) { $ets = $true } }
    $gta = $false
    foreach ($titulo in $titulos) {
        foreach ($padraoTitulo in $cfg.gtaTitulos) {
            if ($titulo -match [regex]::Escape([string]$padraoTitulo)) { $gta = $true }
        }
    }
    return @{
        soulframe = @{ rodando = [bool]$soul; provavel = $false }
        ets = @{ rodando = [bool]$ets; provavel = $false }
        gta = @{ rodando = [bool]$gta; provavel = $true }
    }
}

# --- OBS websocket v5 (v9.63): 2 conexoes por leitura, cache 15s, senha local ---
# Antes: 1 conexao por entrada de audio a cada 5s = conectando/desconectando
# sem parar. Agora volume/mudo de todas vao numa conexao so (chave unica).
$script:ObsCache = $null
$script:ObsCacheQuando = [DateTime]::MinValue
function Config-Obs {
    $arq = Join-Path $Pasta 'obs.json'
    $cfg = @{ host = '127.0.0.1'; porta = 4455; senha = '' }
    if (-not (Test-Path -LiteralPath $arq)) {
        try { Set-Content -LiteralPath $arq -Value ($cfg | ConvertTo-Json) -Encoding UTF8 } catch {}
        return $cfg
    }
    try {
        $d = Get-Content -LiteralPath $arq -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($d.host) { $cfg.host = [string]$d.host }
        if ($d.porta) { $cfg.porta = [int]$d.porta }
        if ($null -ne $d.senha) { $cfg.senha = [string]$d.senha }
    } catch {}
    return $cfg
}
function Obs-Sha256Base64([string]$Texto) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Texto)
        return [Convert]::ToBase64String($sha.ComputeHash($bytes))
    } finally { $sha.Dispose() }
}
function Obs-Enviar($Ws, $Obj) {
    $json = $Obj | ConvertTo-Json -Depth 8 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $seg = [System.ArraySegment[byte]]::new($bytes)
    $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true,
        [System.Threading.CancellationToken]::None).Wait(3000) | Out-Null
}
function Obs-Receber($Ws) {
    $buffer = New-Object byte[] 65536
    $ms = New-Object System.IO.MemoryStream
    try {
        do {
            $seg = [System.ArraySegment[byte]]::new($buffer)
            $r = $Ws.ReceiveAsync($seg, [System.Threading.CancellationToken]::None)
            if (-not $r.Wait(3000)) { throw 'tempo esgotado no OBS' }
            $ms.Write($buffer, 0, $r.Result.Count)
        } while (-not $r.Result.EndOfMessage)
        $texto = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        return ($texto | ConvertFrom-Json)
    } finally { $ms.Dispose() }
}
function Obs-Pedidos($Pedidos) {
    # $Pedidos: lista de @{tipo='GetSceneList'; dados=@{}} -> hashtable tipo->responseData
    $cfg = Config-Obs
    $ws = [System.Net.WebSockets.ClientWebSocket]::new()
    try {
        $uri = [Uri]("ws://" + $cfg.host + ":" + $cfg.porta)
        if (-not $ws.ConnectAsync($uri, [System.Threading.CancellationToken]::None).Wait(2500)) {
            throw 'sem conexao'
        }
        $hello = Obs-Receber $ws
        $identify = @{ op = 1; d = @{ rpcVersion = 1 } }
        if ($hello.d.authentication) {
            if (-not $cfg.senha) { return @{ __erro = 'senha' } }
            $segredo = Obs-Sha256Base64 ($cfg.senha + [string]$hello.d.authentication.salt)
            $identify.d.authentication = Obs-Sha256Base64 ($segredo + [string]$hello.d.authentication.challenge)
        }
        Obs-Enviar $ws $identify
        $identified = Obs-Receber $ws
        if ($identified.op -ne 2) { return @{ __erro = 'senha' } }
        $respostas = @{}
        $n = 0
        foreach ($pedido in $Pedidos) {
            $n++
            $id = 'mz' + $n
            $msg = @{ op = 6; d = @{ requestType = $pedido.tipo; requestId = $id } }
            if ($pedido.dados) { $msg.d.requestData = $pedido.dados }
            Obs-Enviar $ws $msg
            do { $resp = Obs-Receber $ws } while ($resp.op -ne 7 -or $resp.d.requestId -ne $id)
            $chave = $(if ($pedido.chave) { [string]$pedido.chave } else { $pedido.tipo })
            if ($resp.d.requestStatus.result) { $respostas[$chave] = $resp.d.responseData }
            else { $respostas[$chave] = $null }
        }
        return $respostas
    } catch {
        return @{ __erro = 'fechado'; __detalhe = $_.Exception.Message }
    } finally {
        try { $ws.Dispose() } catch {}
    }
}
function Estado-Obs {
    if ($script:ObsCache -and ((Get-Date) - $script:ObsCacheQuando).TotalSeconds -lt 15) {
        return $script:ObsCache
    }
    $r = Obs-Pedidos @(
        @{ tipo = 'GetSceneList' }, @{ tipo = 'GetStreamStatus' },
        @{ tipo = 'GetRecordStatus' }, @{ tipo = 'GetInputList' }
    )
    if ($r.__erro) {
        $estado = @{ conectado = $false; estado = $r.__erro
            mensagem = $(if ($r.__erro -eq 'senha') {
                'OBS pedindo senha: coloca a senha do websocket no obs.json local da pasta do monitorzinho.'
            } else {
                'Abre o OBS e liga Ferramentas, Configuracoes do servidor WebSocket, porta 4455.'
            }) }
        $script:ObsCache = $estado; $script:ObsCacheQuando = Get-Date
        return $estado
    }
    $cenas = @(); $atual = ''
    if ($r.GetSceneList) {
        $atual = [string]$r.GetSceneList.currentProgramSceneName
        $cenas = @($r.GetSceneList.scenes | ForEach-Object { [string]$_.sceneName })
        [array]::Reverse($cenas)
    }
    $entradas = @()
    if ($r.GetInputList -and $r.GetInputList.inputs) {
        $pedidosVol = @(); $nomes = @()
        foreach ($inp in @($r.GetInputList.inputs | Select-Object -First 12)) {
            $nome = [string]$inp.inputName; $nomes += $nome
            $pedidosVol += @{ tipo = 'GetInputVolume'; chave = ('vol|' + $nome); dados = @{ inputName = $nome } }
            $pedidosVol += @{ tipo = 'GetInputMute'; chave = ('mudo|' + $nome); dados = @{ inputName = $nome } }
        }
        $rv = Obs-Pedidos $pedidosVol
        if (-not $rv.__erro) {
            foreach ($nome in $nomes) {
                $vol = $rv[('vol|' + $nome)]; $mut = $rv[('mudo|' + $nome)]
                if ($null -ne $vol) {
                    $entradas += @{ nome = $nome
                        volume = [double]$vol.inputVolumeMul
                        mudo = [bool]($mut -and $mut.inputMuted) }
                }
                if ($entradas.Count -ge 3) { break }
            }
        }
    }
    $estado = @{ conectado = $true; estado = 'ok'; cenaAtual = $atual; cenas = @($cenas)
        stream = [bool]($r.GetStreamStatus -and $r.GetStreamStatus.outputActive)
        gravando = [bool]($r.GetRecordStatus -and $r.GetRecordStatus.outputActive)
        entradas = @($entradas) }
    $script:ObsCache = $estado; $script:ObsCacheQuando = Get-Date
    return $estado
}
function Executar-Obs($Dados) {
    $acao = ([string]$Dados.acao).Trim().ToLower()
    $estado = Estado-Obs
    if (-not $estado.conectado) { return @{ ok = $false; mensagem = $estado.mensagem } }
    if ($acao -eq 'cena') {
        $cena = [string]$Dados.cena
        if ($cena -notin @($estado.cenas)) { return @{ ok = $false; mensagem = 'cena desconhecida' } }
        $r = Obs-Pedidos @(@{ tipo = 'SetCurrentProgramScene'; dados = @{ sceneName = $cena } })
    } elseif ($acao -eq 'volume' -or $acao -eq 'mudo') {
        $nome = [string]$Dados.nome
        $entrada = @($estado.entradas | Where-Object { $_.nome -eq $nome })[0]
        if (-not $entrada) { return @{ ok = $false; mensagem = 'entrada desconhecida' } }
        if ($acao -eq 'volume') {
            $nivel = [double]$entrada.volume + [double]$Dados.delta
            if ($nivel -lt 0) { $nivel = 0 }; if ($nivel -gt 1) { $nivel = 1 }
            $r = Obs-Pedidos @(@{ tipo = 'SetInputVolume'; dados = @{ inputName = $nome; inputVolumeMul = $nivel } })
        } else {
            $r = Obs-Pedidos @(@{ tipo = 'SetInputMute'; dados = @{ inputName = $nome; inputMuted = [bool]$Dados.mudo } })
        }
    } else {
        return @{ ok = $false; mensagem = 'acao desconhecida' }
    }
    if ($r.__erro) { return @{ ok = $false; mensagem = 'OBS nao respondeu, tenta de novo' } }
    # Remenda o cache com o que acabou de mudar: proxima leitura do tablet
    # nao reconecta no OBS so pra confirmar o proprio toque.
    if ($script:ObsCache -and $script:ObsCache.conectado) {
        if ($acao -eq 'cena') { $script:ObsCache.cenaAtual = $cena }
        elseif ($acao -eq 'volume') { $entrada.volume = $nivel }
        elseif ($acao -eq 'mudo') { $entrada.mudo = [bool]$Dados.mudo }
        $script:ObsCacheQuando = Get-Date
    }
    return @{ ok = $true; mensagem = 'ok' }
}

# --- Feed de eventos das lives (v9.52) ---
$script:EventosCache = $null
$script:EventosCacheQuando = [DateTime]::MinValue
$script:EventosDisparado = $false
function Garantir-Eventos {
    if ($script:EventosDisparado) { return }
    $script:EventosDisparado = $true
    $scriptEv = Join-Path $Pasta 'eventos.ps1'
    if (Test-Path -LiteralPath $scriptEv) {
        try {
            Start-Process powershell.exe -WindowStyle Hidden -ArgumentList `
                '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $scriptEv + '"')
        } catch {}
    }
}
function Estado-Eventos {
    Garantir-Eventos
    $eventos = @()
    $arq = Join-Path $Pasta 'eventos.jsonl'
    if (Test-Path -LiteralPath $arq) {
        try {
            foreach ($linha in @(Get-Content -LiteralPath $arq -Tail 30 -Encoding UTF8)) {
                try { $eventos += ($linha | ConvertFrom-Json) } catch {}
            }
        } catch {}
    }
    if ($script:EventosCache -and ((Get-Date) - $script:EventosCacheQuando).TotalSeconds -lt 60) {
        return @{ eventos = @($eventos); plataformas = $script:EventosCache }
    }
    $plat = @{
        twitch = @{ estado = 'sem leitura'; espectadores = $null }
        youtube = @{ estado = 'sem leitura'; espectadores = $null }
        tiktok = @{ estado = 'sem leitura'; espectadores = $null }
        egame = @{ estado = 'sem leitura'; espectadores = $null }
    }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $up = (Invoke-WebRequest -Uri 'https://decapi.me/twitch/uptime/weelziin' -TimeoutSec 4 -UseBasicParsing).Content
        if ($up -match 'offline|not live') { $plat.twitch.estado = 'offline' }
        else {
            $plat.twitch.estado = 'ao vivo'
            try {
                $viewers = (Invoke-WebRequest -Uri 'https://decapi.me/twitch/viewercount/weelziin' -TimeoutSec 4 -UseBasicParsing).Content
                $plat.twitch.espectadores = [int]($viewers -replace '\D','')
            } catch {}
        }
    } catch {}
    try {
        $html = (Invoke-WebRequest -Uri 'https://www.youtube.com/@WeelZiinYT/live' -TimeoutSec 5 -UseBasicParsing).Content
        if ($html -match '"isLiveNow":true') { $plat.youtube.estado = 'ao vivo' }
        elseif ($html -match 'isLive') { $plat.youtube.estado = 'offline' }
    } catch {}
    $script:EventosCache = $plat; $script:EventosCacheQuando = Get-Date
    return @{ eventos = @($eventos); plataformas = $plat }
}


function Atender-Pedido($Stream, $Pedido) {
    $caminho = [System.Uri]::UnescapeDataString($Pedido.Caminho)

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/clima/tela') {
        $jsonClima = $null
        try { $jsonClima = Clima-Tela-Json } catch {}
        if ($jsonClima) {
            $extrasClima = ''
            if ($script:ClimaTelaVelho) { $extrasClima = "X-Desatualizado: 1`r`n" }
            Enviar-Resposta $Stream 200 'application/json; charset=utf-8' ([System.Text.Encoding]::UTF8.GetBytes([string]$jsonClima)) $extrasClima
        } else {
            Enviar-Json $Stream 503 @{ erro = 'sem dados' }
        }
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/clima') {
        Enviar-Json $Stream 200 (Estado-Clima)
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/musica') {
        Enviar-Json $Stream 200 (Estado-Musica)
        return
    }

    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/musica/comando') {
        $comando = ''
        try {
            $dados = $Pedido.Corpo | ConvertFrom-Json
            $comando = ([string]$dados.comando).Trim().ToLower()
        } catch {}
        $resultado = Executar-Comando $comando
        $codigo = 200
        if (-not $resultado.ok) { $codigo = 409 }
        Enviar-Json $Stream $codigo $resultado
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/creditos') {
        $ias = Ler-Creditos
        Enviar-Json $stream 200 @{
            percentual = $ias.mucia.percentual
            mucia = $ias.mucia; gemini = $ias.gemini; claude = $ias.claude
        }
        return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/creditos') {
        $resultado = @{ ok = $false; mensagem = 'dados invalidos' }
        try { $resultado = Salvar-Credito ($Pedido.Corpo | ConvertFrom-Json) } catch {}
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/voz') {
        $resultado = Iniciar-Voz
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/voz/status') {
        Enviar-Json $stream 200 (Ler-VozStatus)
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/mixer') {
        Enviar-Json $Stream 200 (Estado-Mixer)
        return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/mixer') {
        $resultado = @{ ok = $false; mensagem = 'dados invalidos' }
        try { $resultado = Definir-Mixer ($Pedido.Corpo | ConvertFrom-Json) } catch {}
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/ets/telemetria') {
        Enviar-Json $Stream 200 (Ler-TelemetriaEts)
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/ets') {
        Enviar-Json $Stream 200 @{ foco = [bool](Ets-EmFoco) }
        return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/ets') {
        $acao = ''; $enviadoEm = 0
        try { $corpoEts = $Pedido.Corpo | ConvertFrom-Json; $acao = ([string]$corpoEts.acao).Trim().ToLower(); $enviadoEm = $corpoEts.enviadoEm } catch {}
        $resultado = Executar-Ets $acao $enviadoEm
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/spotify/abrir') {
        $resultado = Abrir-Spotify
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/gaming') {
        Enviar-Json $Stream 200 (Estado-Gaming); return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/obs') {
        Enviar-Json $Stream 200 (Estado-Obs); return
    }
    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/obs') {
        $resultado = @{ ok = $false; mensagem = 'dados invalidos' }
        try { $resultado = Executar-Obs ($Pedido.Corpo | ConvertFrom-Json) } catch {}
        Enviar-Json $stream $(if ($resultado.ok) { 200 } else { 409 }) $resultado
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/eventos') {
        Enviar-Json $Stream 200 (Estado-Eventos); return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/mapa/status') {
        Enviar-Json $Stream 200 @{ estado = (Garantir-TilesMapa) }
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/pc') {
        Enviar-Json $Stream 200 (Estado-Pc)
        return
    }

    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/abrir') {
        $nome = ''
        try {
            $dados = $Pedido.Corpo | ConvertFrom-Json
            $nome = ([string]$dados.nome).Trim()
        } catch {}
        $resultado = Abrir-Atalho $nome
        $codigo = 200
        if (-not $resultado.ok) { $codigo = 409 }
        Enviar-Json $Stream $codigo $resultado
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/programas') {
        Enviar-Json $Stream 200 @{ programas = @(Programas-Instalados) }
        return
    }

    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/api/atalhos') {
        Enviar-Json $Stream 200 (Ler-Atalhos)
        return
    }

    if ($Pedido.Metodo -eq 'POST' -and $caminho -eq '/api/atalhos') {
        $resultado = @{ ok = $false; mensagem = 'dados invalidos' }
        try {
            $dados = $Pedido.Corpo | ConvertFrom-Json
            if ($dados.grupos) { $resultado = Salvar-Atalhos $dados }
        } catch {}
        $codigo = 200
        if (-not $resultado.ok) { $codigo = 409 }
        Enviar-Json $Stream $codigo $resultado
        return
    }

    # Mapa GTA 6 (v9.50): tiles leves gerados no notebook a partir de
    # mapa.jpg local (imagem nunca vai pro GitHub). Rota estrita.
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/mapa-tiles/meta.json') { [void](Garantir-TilesMapa) }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -match '^/mapa-tiles/(z[0-2]/\d+_\d+\.jpg|meta\.json)$') {
        $relTile = $Matches[1].Replace('/', '\')
        $arqTile = Join-Path (Join-Path $Pasta 'mapa-tiles') $relTile
        if (Test-Path -LiteralPath $arqTile -PathType Leaf) {
            $tipoTile = 'image/jpeg'
            if ($relTile -eq 'meta.json') { $tipoTile = 'application/json; charset=utf-8' }
            Enviar-Resposta $Stream 200 $tipoTile ([System.IO.File]::ReadAllBytes($arqTile)) ''
        } else {
            Enviar-Resposta $Stream 404 'text/plain; charset=utf-8' `
                ([System.Text.Encoding]::UTF8.GetBytes('tile nao encontrado')) ''
        }
        return
    }
    if ($Pedido.Metodo -eq 'GET' -and $caminho -eq '/mapa.jpg') {
        # A imagem fonte fica so no notebook; o tablet ve apenas tiles.
        Enviar-Resposta $Stream 404 'text/plain; charset=utf-8' `
            ([System.Text.Encoding]::UTF8.GetBytes('Arquivo nao encontrado')) ''
        return
    }

    if ($Pedido.Metodo -ne 'GET') {
        Enviar-Json $Stream 404 @{ ok = $false; erro = 'rota nao encontrada' }
        return
    }

    if ($caminho -eq '/' -or $caminho -eq '') {
        Enviar-Resposta $Stream 302 'text/plain; charset=utf-8' ([byte[]]@()) `
            "Location: /descanso.html`r`n"
        return
    }

    $relativo = $caminho.TrimStart('/').Replace('/', '\')
    $completo = [System.IO.Path]::GetFullPath((Join-Path $PastaCompleta $relativo))
    $extensao = [System.IO.Path]::GetExtension($completo).ToLower()
    $nomeArquivo = [System.IO.Path]::GetFileName($completo).ToLower()
    if ($nomeArquivo -in @('creditos.json','ets.json','voz-status.json','atalhos.json','album.txt','localizacao.txt','creditos.txt','obs.json','eventos.jsonl','gaming.json') -or
        -not $completo.StartsWith($PastaCompleta + '\') -or
        $extensao -notin $ExtensoesPermitidas -or
        -not (Test-Path -LiteralPath $completo -PathType Leaf)) {
        Enviar-Resposta $Stream 404 'text/plain; charset=utf-8' `
            ([System.Text.Encoding]::UTF8.GetBytes('Arquivo nao encontrado')) ''
        return
    }

    $tipos = @{
        '.html' = 'text/html; charset=utf-8'
        '.htm'  = 'text/html; charset=utf-8'
        '.js'   = 'application/javascript; charset=utf-8'
        '.css'  = 'text/css; charset=utf-8'
        '.json' = 'application/json; charset=utf-8'
        '.jpg'  = 'image/jpeg'; '.jpeg' = 'image/jpeg'
        '.png'  = 'image/png'; '.gif' = 'image/gif'
        '.webp' = 'image/webp'; '.svg' = 'image/svg+xml'
        '.ico'  = 'image/x-icon'
        '.mp3'  = 'audio/mpeg'; '.ogg' = 'audio/ogg'; '.wav' = 'audio/wav'
    }
    $tipo = $tipos[$extensao]
    if (-not $tipo) { $tipo = 'application/octet-stream' }
    $corpo = [System.IO.File]::ReadAllBytes($completo)
    Enviar-Resposta $Stream 200 $tipo $corpo ''
}

function Ips-Locais {
    $ips = @()
    try {
        $enderecos = [System.Net.Dns]::GetHostAddresses(
            [System.Net.Dns]::GetHostName())
        foreach ($endereco in $enderecos) {
            if ($endereco.AddressFamily -eq
                [System.Net.Sockets.AddressFamily]::InterNetwork) {
                $ip = $endereco.ToString()
                if (-not $ip.StartsWith('127.') -and
                    -not $ip.StartsWith('169.254.') -and
                    $ips -notcontains $ip) {
                    $ips += $ip
                }
            }
        }
    } catch {}
    return $ips
}

# ---------------------------------------------------------------------------

$ouvinte = [System.Net.Sockets.TcpListener]::new(
    [System.Net.IPAddress]::Any, $Porta)
try {
    $ouvinte.Start()
} catch {
    Registrar-Log ('nao consegui abrir a porta ' + $Porta + ': ' + $_.Exception.Message)
    Write-Host ''
    Write-Host 'Nao consegui abrir a porta do monitorzinho.'
    Write-Host 'Provavelmente ja tem outro monitorzinho rodando: feche a outra janela e tente de novo.'
    Write-Host ("Detalhe: " + $_.Exception.Message)
    exit 1
}

Registrar-Log ('no ar na porta ' + $Porta + ' (processo ' + $PID + ')')
try { [void](Garantir-Creditos) } catch {}
try { [void](Garantir-TilesMapa) } catch {}
try { Garantir-Eventos } catch {}

# auto-update: confere o GitHub ao ligar e a cada 15 minutos, escondido.
# So dispara depois que a porta abriu: antes, o atualizador podia
# reiniciar o servidor no meio da propria partida.
try {
    $atualizador = Join-Path $Pasta 'atualizar.ps1'
    if (Test-Path $atualizador) {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $atualizador + '"'),'-Loop'
    }
} catch {
    Registrar-Log ('nao consegui disparar o atualizador: ' + $_.Exception.Message)
}

Write-Host 'Monitorzinho no ar (sem instalar nada).'
Write-Host ''
Write-Host 'Abra no tablet, no mesmo Wi-Fi do notebook:'
$ips = @(Ips-Locais)
if ($ips.Count -gt 0) {
    foreach ($ip in $ips) {
        Write-Host ("  http://" + $ip + ":" + $Porta + "/descanso.html")
    }
} else {
    Write-Host ("  http://IP-DO-NOTEBOOK:" + $Porta + "/descanso.html")
    Write-Host '  (rode ipconfig no Prompt para achar o IPv4 do Wi-Fi)'
}
Write-Host ''
Write-Host 'Deixe esta janela aberta enquanto usar o monitorzinho.'
Write-Host 'Para desligar, feche a janela ou aperte Ctrl+C.'
Write-Host ''

while ($true) {
    $cliente = $null
    $stream = $null
    try {
        $cliente = $ouvinte.AcceptTcpClient()
        $cliente.ReceiveTimeout = 5000
        $cliente.SendTimeout = 5000
        $stream = $cliente.GetStream()
        $pedido = Ler-Pedido $stream
        if ($null -ne $pedido) {
            if ($pedido.Caminho -ne '/api/ets/telemetria') { Write-Host ($pedido.Metodo + ' ' + $pedido.Caminho) }
            Atender-Pedido $stream $pedido
        }
    } catch {
        # Um pedido quebrado nao derruba o servidor.
        try {
            if ($null -ne $stream) {
                Enviar-Json $stream 500 @{ ok = $false; erro = 'erro interno' }
            }
        } catch {}
    } finally {
        try { if ($null -ne $stream) { $stream.Close() } } catch {}
        try { if ($null -ne $cliente) { $cliente.Close() } } catch {}
    }
}
