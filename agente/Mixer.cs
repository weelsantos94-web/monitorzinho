using System.Diagnostics;
using System.Runtime.InteropServices;

namespace MonitorzinhoAgente;

// Mesa de som por aplicativo (WASAPI) — mesmo COM que o servidor.ps1
// compilava via Add-Type, agora codigo de verdade no agente.
public static class Mixer
{
    public sealed record Sessao(string processo, double volume, bool mudo);

    public static List<Sessao> Listar()
    {
        var resultado = new List<Sessao>();
        var vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        ParaCadaSessao((nome, volume) =>
        {
            if (vistos.Contains(nome)) return;
            if (volume.GetMasterVolume(out var atual) != 0) return;
            volume.GetMute(out var mudo);
            vistos.Add(nome);
            resultado.Add(new Sessao(nome, Math.Round(atual, 2), mudo));
        });
        return resultado;
    }

    public static (bool ok, string mensagem) Definir(
        string processo, double? nivel, bool? mudo)
    {
        if (string.IsNullOrWhiteSpace(processo)) return (false, "sem processo");
        if (!Listar().Any(s => s.processo.Equals(processo,
                StringComparison.OrdinalIgnoreCase)))
            return (false, "app nao esta tocando");
        bool mexeu = false;
        ParaCadaSessao((nome, volume) =>
        {
            if (!nome.Equals(processo, StringComparison.OrdinalIgnoreCase)) return;
            if (mudo != null && volume.SetMute(mudo.Value, IntPtr.Zero) == 0)
                mexeu = true;
            if (nivel != null && volume.SetMasterVolume(
                    (float)Math.Clamp(nivel.Value, 0, 1), IntPtr.Zero) == 0)
                mexeu = true;
        });
        return mexeu ? (true, "ok") : (false, "nao mexeu");
    }

    // Volume so do Spotify: mesmo alvo em todas as sessoes/saidas.
    public static bool AjustarSpotify(float delta)
    {
        bool mexeu = false;
        float? alvo = null;
        ParaCadaSessao((nome, volume) =>
        {
            if (!nome.Equals("Spotify", StringComparison.OrdinalIgnoreCase)) return;
            if (volume.GetMasterVolume(out var atual) != 0) return;
            alvo ??= Math.Clamp(atual + delta, 0f, 1f);
            volume.SetMute(false, IntPtr.Zero);
            if (volume.SetMasterVolume(alvo.Value, IntPtr.Zero) == 0) mexeu = true;
        });
        return mexeu;
    }

    private static void ParaCadaSessao(Action<string, ISimpleAudioVolume> acao)
    {
        try
        {
            var enumerador = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
            if (enumerador.EnumAudioEndpoints(0, 1, out var dispositivos) != 0) return;
            dispositivos.GetCount(out var totalDispositivos);
            for (uint d = 0; d < totalDispositivos; d++)
            {
                if (dispositivos.Item(d, out var dispositivo) != 0) continue;
                var iid = typeof(IAudioSessionManager2).GUID;
                if (dispositivo.Activate(ref iid, 23, IntPtr.Zero, out var obj) != 0)
                    continue;
                var gerente = (IAudioSessionManager2)obj;
                if (gerente.GetSessionEnumerator(out var sessoes) != 0) continue;
                sessoes.GetCount(out var total);
                for (int i = 0; i < total; i++)
                {
                    if (sessoes.GetSession(i, out var sessao) != 0) continue;
                    if (sessao is not IAudioSessionControl2 sessao2) continue;
                    if (sessao2.IsSystemSoundsSession() == 0) continue;
                    if (sessao2.GetProcessId(out var pid) != 0 || pid == 0) continue;
                    string nome;
                    try { nome = Process.GetProcessById((int)pid).ProcessName; }
                    catch { continue; }
                    if (sessao is ISimpleAudioVolume volume) acao(nome, volume);
                }
            }
        }
        catch (Exception ex) { Ambiente.Log("mixer: " + ex.Message); }
    }

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
    }
    [Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceCollection
    {
        int GetCount(out uint count);
        int Item(uint index, out IMMDevice device);
    }
    [Guid("D666063F-1587-4E43-81F1-B948E807363F"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice
    {
        int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
            [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    }
    [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionManager2
    {
        int GetAudioSessionControl(IntPtr sessionGuid, int streamFlags, out IntPtr control);
        int GetSimpleAudioVolume(IntPtr sessionGuid, int streamFlags, out IntPtr volume);
        int GetSessionEnumerator(out IAudioSessionEnumerator enumerator);
    }
    [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionEnumerator
    {
        int GetCount(out int count);
        int GetSession(int index, out IAudioSessionControl session);
    }
    [Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl
    {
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
    [Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl2
    {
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
    [Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ISimpleAudioVolume
    {
        int SetMasterVolume(float level, IntPtr ctx);
        int GetMasterVolume(out float level);
        int SetMute(bool mute, IntPtr ctx);
        int GetMute(out bool mute);
    }
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumeratorComObject { }
}
