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

$ExtensoesPermitidas = @('.html', '.htm', '.js', '.css', '.json',
    '.jpg', '.jpeg', '.png', '.gif', '.webp', '.svg', '.ico',
    '.mp3', '.ogg', '.wav')

$script:CacheQuando = [DateTime]::MinValue
$script:CacheEstado = $null
$script:WinRtPronto = $false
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
        if (-not $musica) { $musica = 'Spotify' }
        return @{
            aberto  = $true
            tocando = ($status -eq 4)
            musica  = $musica
            artista = $artista
            capa    = (Capa-ViaWinRt $props)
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
    }

    $agora = Get-Date
    if ($null -ne $script:CacheEstado -and
        ($agora - $script:CacheQuando).TotalSeconds -lt 2) {
        return $script:CacheEstado
    }

    $processos = @(Get-Process -Name Spotify -ErrorAction SilentlyContinue)
    if ($processos.Count -eq 0) {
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
                    musica = 'Pausado'; artista = 'Spotify'; capa = ''
                }
            } elseif ($titulo -match '^(.*?) - (.+)$') {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $Matches[2].Trim()
                    artista = $Matches[1].Trim()
                    capa = ''
                }
            } else {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $titulo; artista = 'Spotify'; capa = ''
                }
            }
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
        if ($Comando -eq 'play') { $operacao = $sessao.TryTogglePlayPauseAsync() }
        elseif ($Comando -eq 'proxima') { $operacao = $sessao.TrySkipNextAsync() }
        elseif ($Comando -eq 'anterior') { $operacao = $sessao.TrySkipPreviousAsync() }
        else { return $false }
        return [bool](Aguardar-WinRt $operacao ([bool]))
    } catch { return $false }
}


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
        if (-not $musica) { $musica = 'Spotify' }
        return @{
            aberto  = $true
            tocando = ($status -eq 4)
            musica  = $musica
            artista = $artista
            capa    = (Capa-ViaWinRt $props)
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
    }

    $agora = Get-Date
    if ($null -ne $script:CacheEstado -and
        ($agora - $script:CacheQuando).TotalSeconds -lt 2) {
        return $script:CacheEstado
    }

    $processos = @(Get-Process -Name Spotify -ErrorAction SilentlyContinue)
    if ($processos.Count -eq 0) {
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
                    musica = 'Pausado'; artista = 'Spotify'; capa = ''
                }
            } elseif ($titulo -match '^(.*?) - (.+)$') {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $Matches[2].Trim()
                    artista = $Matches[1].Trim()
                    capa = ''
                }
            } else {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $titulo; artista = 'Spotify'; capa = ''
                }
            }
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
        if ($Comando -eq 'play') { $operacao = $sessao.TryTogglePlayPauseAsync() }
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
                float novo = atual + delta;
                if (novo < 0f) novo = 0f;
                if (novo > 1f) novo = 1f;
                if (volume.SetMasterVolume(novo, IntPtr.Zero) == 0) mexeu = true;
            }
        }
        return mexeu;
    }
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
        if (-not $musica) { $musica = 'Spotify' }
        return @{
            aberto  = $true
            tocando = ($status -eq 4)
            musica  = $musica
            artista = $artista
            capa    = (Capa-ViaWinRt $props)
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
    }

    $agora = Get-Date
    if ($null -ne $script:CacheEstado -and
        ($agora - $script:CacheQuando).TotalSeconds -lt 2) {
        return $script:CacheEstado
    }

    $processos = @(Get-Process -Name Spotify -ErrorAction SilentlyContinue)
    if ($processos.Count -eq 0) {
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
                    musica = 'Pausado'; artista = 'Spotify'; capa = ''
                }
            } elseif ($titulo -match '^(.*?) - (.+)$') {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $Matches[2].Trim()
                    artista = $Matches[1].Trim()
                    capa = ''
                }
            } else {
                $estado = @{
                    aberto = $true; tocando = $true
                    musica = $titulo; artista = 'Spotify'; capa = ''
                }
            }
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
        if ($Comando -eq 'play') { $operacao = $sessao.TryTogglePlayPauseAsync() }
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
        IMMDevice dispositivo;
        if (enumerador.GetDefaultAudioEndpoint(0, 0, out dispositivo) != 0 && enumerador.GetDefaultAudioEndpoint(0, 1, out dispositivo) != 0) return false;
        Guid iid = typeof(IAudioSessionManager2).GUID;
        object obj;
        if (dispositivo.Activate(ref iid, 23, IntPtr.Zero, out obj) != 0) return false;
        var gerente = (IAudioSessionManager2)obj;
        IAudioSessionEnumerator sessoes;
        if (gerente.GetSessionEnumerator(out sessoes) != 0) return false;
        int total;
        sessoes.GetCount(out total);
        bool mexeu = false;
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
            float novo = atual + delta;
            if (novo < 0f) novo = 0f;
            if (novo > 1f) novo = 1f;
            if (volume.SetMasterVolume(novo, IntPtr.Zero) == 0) mexeu = true;
        }
        return mexeu;
    }
}
"@
        $script:VolumeSpotifyPronto = $true
        return $true
    } catch { return $false }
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
    $json = $Dados | ConvertTo-Json -Compress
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

function Atender-Pedido($Stream, $Pedido) {
    $caminho = [System.Uri]::UnescapeDataString($Pedido.Caminho)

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
    if (-not $completo.StartsWith($PastaCompleta + '\') -or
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

# auto-update: confere o GitHub ao ligar e a cada 6 horas, escondido
try {
    $atualizador = Join-Path $Pasta 'atualizar.ps1'
    if (Test-Path $atualizador) {
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $atualizador + '"'),'-Loop'
    }
} catch {}

$ouvinte = [System.Net.Sockets.TcpListener]::new(
    [System.Net.IPAddress]::Any, $Porta)
try {
    $ouvinte.Start()
} catch {
    Write-Host ''
    Write-Host 'Nao consegui abrir a porta do monitorzinho.'
    Write-Host 'Provavelmente ja tem outro monitorzinho rodando: feche a outra janela e tente de novo.'
    Write-Host ("Detalhe: " + $_.Exception.Message)
    exit 1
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
            Write-Host ($pedido.Metodo + ' ' + $pedido.Caminho)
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
