using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Windows.Media.Control;
using Windows.Storage.Streams;

namespace MonitorzinhoAgente;

// Estados que a descanso.html consome. Formatos de JSON identicos aos
// do servidor.ps1 v9.56 — a pagina nao muda.
public static class Estado
{
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(8) };

    // ---------------- Musica (Spotify via SMTC, igual ao PowerShell) ----
    private static object? _musicaCache;
    private static DateTime _musicaQuando = DateTime.MinValue;
    private static (string musica, string artista, string capa, int? pos, int? dur)? _ultimaFaixa;

    public static object Musica()
    {
        if (_musicaCache != null && (DateTime.Now - _musicaQuando).TotalSeconds < 2)
            return _musicaCache;

        var spotify = Process.GetProcessesByName("Spotify");
        Dictionary<string, object?> estado;
        if (spotify.Length == 0)
        {
            _ultimaFaixa = null;
            estado = MusicaFechada();
        }
        else
        {
            estado = FaixaViaSmtc() ?? FaixaViaTitulo(spotify);
            // Pausado nao perde a faixa (regra da v9.51+).
            var nome = estado["musica"] as string ?? "";
            bool valida = nome.Length > 0 &&
                nome is not ("Spotify" or "Spotify Premium" or "Spotify Free" or "Pausado");
            if (valida)
            {
                if (string.IsNullOrEmpty(estado["capa"] as string) &&
                    _ultimaFaixa?.musica == nome)
                    estado["capa"] = _ultimaFaixa.Value.capa;
                _ultimaFaixa = (nome, estado["artista"] as string ?? "",
                    estado["capa"] as string ?? "",
                    estado["posicao"] as int?, estado["duracao"] as int?);
            }
            else if (_ultimaFaixa != null)
            {
                estado["musica"] = _ultimaFaixa.Value.musica;
                estado["artista"] = _ultimaFaixa.Value.artista;
                estado["capa"] = _ultimaFaixa.Value.capa;
                estado["posicao"] ??= _ultimaFaixa.Value.pos;
                estado["duracao"] ??= _ultimaFaixa.Value.dur;
            }
            else estado["musica"] = "Spotify";
        }
        foreach (var p in spotify) p.Dispose();
        _musicaCache = estado;
        _musicaQuando = DateTime.Now;
        return estado;
    }

    private static Dictionary<string, object?> MusicaFechada() => new()
    {
        ["aberto"] = false, ["tocando"] = false, ["musica"] = "",
        ["artista"] = "", ["capa"] = "", ["posicao"] = null, ["duracao"] = null,
    };

    private static GlobalSystemMediaTransportControlsSession? SessaoSpotify()
    {
        var gerenciador = GlobalSystemMediaTransportControlsSessionManager
            .RequestAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5)).Result;
        foreach (var s in gerenciador.GetSessions())
            if (s.SourceAppUserModelId.Contains("spotify",
                    StringComparison.OrdinalIgnoreCase))
                return s;
        return null;
    }

    private static Dictionary<string, object?>? FaixaViaSmtc()
    {
        try
        {
            var sessao = SessaoSpotify();
            if (sessao == null) return null;
            var props = sessao.TryGetMediaPropertiesAsync().AsTask()
                .WaitAsync(TimeSpan.FromSeconds(5)).Result;
            bool tocando = sessao.GetPlaybackInfo().PlaybackStatus ==
                GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
            int? posicao = null, duracao = null;
            try
            {
                var tempo = sessao.GetTimelineProperties();
                if (tempo.EndTime.TotalSeconds > 0)
                {
                    duracao = (int)Math.Round(tempo.EndTime.TotalSeconds);
                    double pos = tempo.Position.TotalSeconds;
                    if (tocando)
                        pos += (DateTimeOffset.Now - tempo.LastUpdatedTime).TotalSeconds;
                    posicao = (int)Math.Round(Math.Clamp(pos, 0, duracao.Value));
                }
            }
            catch { }
            return new Dictionary<string, object?>
            {
                ["aberto"] = true, ["tocando"] = tocando,
                ["musica"] = props.Title ?? "",
                ["artista"] = string.IsNullOrEmpty(props.Artist)
                    ? props.AlbumArtist ?? "" : props.Artist,
                ["capa"] = CapaViaSmtc(props),
                ["posicao"] = posicao, ["duracao"] = duracao,
            };
        }
        catch { return null; }
    }

    private static string CapaViaSmtc(GlobalSystemMediaTransportControlsSessionMediaProperties props)
    {
        try
        {
            if (props.Thumbnail == null) return "";
            var fluxo = props.Thumbnail.OpenReadAsync().AsTask()
                .WaitAsync(TimeSpan.FromSeconds(5)).Result;
            if (fluxo.Size == 0 || fluxo.Size > 600000) return "";
            var leitor = new DataReader(fluxo);
            leitor.LoadAsync((uint)fluxo.Size).AsTask()
                .WaitAsync(TimeSpan.FromSeconds(5)).Wait();
            var bytes = new byte[fluxo.Size];
            leitor.ReadBytes(bytes);
            return "data:image/jpeg;base64," + Convert.ToBase64String(bytes);
        }
        catch { return ""; }
    }

    private static Dictionary<string, object?> FaixaViaTitulo(Process[] spotify)
    {
        var titulo = spotify.Select(p => p.MainWindowTitle)
            .FirstOrDefault(t => !string.IsNullOrEmpty(t)) ?? "";
        var estado = MusicaFechada();
        estado["aberto"] = true;
        if (titulo is "" or "Spotify" or "Spotify Premium" or "Spotify Free")
            return estado;
        var idx = titulo.IndexOf(" - ", StringComparison.Ordinal);
        estado["tocando"] = true;
        if (idx > 0)
        {
            estado["artista"] = titulo[..idx].Trim();
            estado["musica"] = titulo[(idx + 3)..].Trim();
        }
        else estado["musica"] = titulo;
        return estado;
    }

    public static (bool ok, string mensagem) ComandoMusica(string comando)
    {
        var teclas = new Dictionary<string, byte>
        {
            ["play"] = 0xB3, ["anterior"] = 0xB1, ["proxima"] = 0xB0,
        };
        if (comando is "volmais" or "volmenos")
        {
            if (Process.GetProcessesByName("Spotify").Length == 0)
                return (false, "Spotify nao esta aberto");
            bool mexeu = Mixer.AjustarSpotify(comando == "volmais" ? 0.1f : -0.1f);
            _musicaCache = null;
            return mexeu ? (true, "ok") : (false, "nao achei o volume do Spotify");
        }
        if (!teclas.TryGetValue(comando, out var tecla))
            return (false, "comando desconhecido");
        if (Process.GetProcessesByName("Spotify").Length == 0)
            return (false, "Spotify nao esta aberto");
        try
        {
            if (!ComandoViaSmtc(comando)) Teclas.Media(tecla);
        }
        catch { return (false, "falha ao enviar a tecla de midia"); }
        _musicaCache = null;
        return (true, "ok");
    }

    private static bool ComandoViaSmtc(string comando)
    {
        try
        {
            var sessao = SessaoSpotify();
            if (sessao == null) return false;
            var operacao = comando switch
            {
                "play" => sessao.GetPlaybackInfo().PlaybackStatus ==
                        GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing
                    ? sessao.TryPauseAsync() : sessao.TryPlayAsync(),
                "proxima" => sessao.TrySkipNextAsync(),
                "anterior" => sessao.TrySkipPreviousAsync(),
                _ => null,
            };
            return operacao != null && operacao.AsTask()
                .WaitAsync(TimeSpan.FromSeconds(5)).Result;
        }
        catch { return false; }
    }

    public static (bool ok, string mensagem) AbrirSpotify()
    {
        var tentativa = AbrirAtalho("Spotify");
        if (tentativa.ok) return tentativa;
        var candidatos = new[]
        {
            Path.Combine(Environment.GetFolderPath(
                Environment.SpecialFolder.ApplicationData), "Spotify", "Spotify.exe"),
            Path.Combine(Environment.GetFolderPath(
                Environment.SpecialFolder.LocalApplicationData),
                "Microsoft", "WindowsApps", "Spotify.exe"),
        };
        foreach (var exe in candidatos)
        {
            if (!File.Exists(exe)) continue;
            try
            {
                Process.Start(new ProcessStartInfo(exe) { UseShellExecute = true });
                return (true, "abrindo o Spotify");
            }
            catch { }
        }
        try
        {
            Process.Start(new ProcessStartInfo("spotify:") { UseShellExecute = true });
            return (true, "abrindo o Spotify");
        }
        catch { return (false, "nao achei o Spotify no notebook"); }
    }

    // ---------------- PC (stats) ----------------
    [StructLayout(LayoutKind.Sequential)]
    private struct MemoriaStatus
    {
        public uint Tamanho; public uint Carga;
        public ulong TotalFisica; public ulong LivreFisica;
        public ulong TotalPagina; public ulong LivrePagina;
        public ulong TotalVirtual; public ulong LivreVirtual;
        public ulong LivreVirtualEstendida;
    }
    [DllImport("kernel32.dll")] private static extern bool GlobalMemoryStatusEx(ref MemoriaStatus m);
    [DllImport("kernel32.dll")] private static extern bool GetSystemTimes(
        out long ocioso, out long kernel, out long usuario);
    [DllImport("kernel32.dll")] private static extern bool GetSystemPowerStatus(out Energia e);
    [StructLayout(LayoutKind.Sequential)]
    private struct Energia
    {
        public byte Ac; public byte BateriaFlag; public byte BateriaPct;
        public byte Reserva; public uint SegundosRestantes; public uint SegundosTotal;
    }

    private static object? _pcCache;
    private static DateTime _pcQuando = DateTime.MinValue;
    private static (long ocioso, long total)? _cpuAnterior;
    private static (long recebido, long enviado, DateTime quando)? _redeAnterior;
    private static Dictionary<string, object?>? _pcLento;
    private static DateTime _pcLentoQuando = DateTime.MinValue;

    public static object Pc()
    {
        if (_pcCache != null && (DateTime.Now - _pcQuando).TotalSeconds < 2.5)
            return _pcCache;

        int? cpu = null;
        try
        {
            GetSystemTimes(out var ocioso, out var kernel, out var usuario);
            long total = kernel + usuario;
            if (_cpuAnterior != null && total > _cpuAnterior.Value.total)
            {
                double uso = 1.0 - (double)(ocioso - _cpuAnterior.Value.ocioso) /
                             (total - _cpuAnterior.Value.total);
                cpu = (int)Math.Clamp(Math.Round(uso * 100), 0, 100);
            }
            _cpuAnterior = (ocioso, total);
        }
        catch { }

        double? ramUsada = null, ramTotal = null;
        try
        {
            var m = new MemoriaStatus { Tamanho = (uint)Marshal.SizeOf<MemoriaStatus>() };
            if (GlobalMemoryStatusEx(ref m))
            {
                ramTotal = Math.Round(m.TotalFisica / 1073741824.0, 1);
                ramUsada = Math.Round((m.TotalFisica - m.LivreFisica) / 1073741824.0, 1);
            }
        }
        catch { }

        double? redeDown = null, redeUp = null;
        try
        {
            long recebido = 0, enviado = 0;
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                var s = nic.GetIPStatistics();
                recebido += s.BytesReceived;
                enviado += s.BytesSent;
            }
            if (_redeAnterior != null)
            {
                double seg = (DateTime.Now - _redeAnterior.Value.quando).TotalSeconds;
                if (seg > 0)
                {
                    redeDown = Math.Max(0, Math.Round(
                        (recebido - _redeAnterior.Value.recebido) * 8 / seg / 1048576.0, 1));
                    redeUp = Math.Max(0, Math.Round(
                        (enviado - _redeAnterior.Value.enviado) * 8 / seg / 1048576.0, 1));
                }
            }
            _redeAnterior = (recebido, enviado, DateTime.Now);
        }
        catch { }

        if (_pcLento == null || (DateTime.Now - _pcLentoQuando).TotalSeconds >= 60)
        {
            int? ping = null, bateria = null;
            try
            {
                using var pinger = new Ping();
                var r = pinger.Send("1.1.1.1", 300);
                if (r.Status == IPStatus.Success) ping = (int)r.RoundtripTime;
            }
            catch { }
            try
            {
                if (GetSystemPowerStatus(out var e) && e.BateriaPct <= 100)
                    bateria = e.BateriaPct;
            }
            catch { }
            var discos = new List<object>();
            try
            {
                foreach (var d in DriveInfo.GetDrives())
                {
                    if (!d.IsReady || d.TotalSize <= 0) continue;
                    discos.Add(new
                    {
                        letra = d.Name.TrimEnd(':', '\\'),
                        livre = Math.Round(d.AvailableFreeSpace / 1073741824.0),
                        total = Math.Round(d.TotalSize / 1073741824.0),
                    });
                }
            }
            catch { }
            _pcLento = new Dictionary<string, object?>
            {
                ["ping"] = ping, ["bateria"] = bateria,
                ["wifi"] = WifiPct(), ["discos"] = discos,
            };
            _pcLentoQuando = DateTime.Now;
        }

        var estado = new Dictionary<string, object?>
        {
            ["cpu"] = cpu, ["ramUsada"] = ramUsada, ["ramTotal"] = ramTotal,
            // GPU: sem sensor confiavel sem pacote extra; null honesto
            // (nunca inventar numero). Frente futura via PDH.
            ["gpu"] = null,
            ["redeDown"] = redeDown, ["redeUp"] = redeUp,
            ["ping"] = _pcLento["ping"], ["bateria"] = _pcLento["bateria"],
            ["discoLivre"] = null, ["discoTotal"] = null,
            ["discos"] = _pcLento["discos"],
            ["ligadoHoras"] = Math.Round(
                TimeSpan.FromMilliseconds(Environment.TickCount64).TotalHours, 1),
            ["wifi"] = _pcLento["wifi"],
        };
        _pcCache = estado;
        _pcQuando = DateTime.Now;
        return estado;
    }

    private static int? WifiPct()
    {
        try
        {
            var psi = new ProcessStartInfo("netsh", "wlan show interfaces")
            {
                RedirectStandardOutput = true, UseShellExecute = false,
                CreateNoWindow = true,
            };
            using var proc = Process.Start(psi);
            if (proc == null) return null;
            var saida = proc.StandardOutput.ReadToEnd();
            proc.WaitForExit(3000);
            foreach (var linha in saida.Split('\n'))
            {
                var t = linha.Trim();
                if (t.EndsWith("%") && t.Contains(':'))
                {
                    var num = t[(t.IndexOf(':') + 1)..].Trim().TrimEnd('%');
                    if (int.TryParse(num, out var pct)) return pct;
                }
            }
        }
        catch { }
        return null;
    }

    // ---------------- Clima ----------------
    private static object? _climaCache;
    private static DateTime _climaQuando = DateTime.MinValue;
    private static string? _climaTelaJson;
    private static DateTime _climaTelaProxima = DateTime.MinValue;
    private static bool _climaTelaVelho;

    public static object Clima()
    {
        if (_climaCache != null && (DateTime.Now - _climaQuando).TotalMinutes < 5)
            return _climaCache;
        var cfg = Ambiente.Config.Clima;
        try
        {
            var url = "https://api.open-meteo.com/v1/forecast?latitude=" + cfg.Latitude +
                "&longitude=" + cfg.Longitude +
                "&current=temperature_2m,weather_code,precipitation,rain,showers" +
                "&hourly=precipitation_probability" +
                "&daily=temperature_2m_max,temperature_2m_min" +
                "&timezone=America%2FSao_Paulo&forecast_days=2";
            var json = Http.GetStringAsync(url).WaitAsync(TimeSpan.FromSeconds(8)).Result;
            var r = JsonNode.Parse(json)!.AsObject();
            int codigo = r["current"]!["weather_code"]!.GetValue<int>();
            var descricao = codigo switch
            {
                >= 1 and <= 3 => "Parcialmente nublado",
                45 or 48 => "Neblina",
                >= 51 and <= 57 => "Garoa",
                >= 61 and <= 67 => "Chuva",
                >= 80 and <= 82 => "Pancadas de chuva",
                >= 95 => "Tempestade",
                _ => "Ceu limpo",
            };
            double mm = r["current"]!["precipitation"]?.GetValue<double>() ?? 0;
            if (mm >= 2.5) descricao = "Chuva forte";
            else if (mm >= 0.5) descricao = "Chuva";
            else if (mm > 0 && !descricao.Contains("huva") && descricao != "Tempestade")
                descricao = "Garoa";

            var chuva = "";
            var horas = r["hourly"]!["time"]!.AsArray();
            var probs = r["hourly"]!["precipitation_probability"]!.AsArray();
            for (int i = 0; i < horas.Count; i++)
            {
                var quando = DateTime.Parse(horas[i]!.GetValue<string>());
                int prob = probs[i]?.GetValue<int>() ?? 0;
                if (quando > DateTime.Now && quando < DateTime.Now.AddHours(12) && prob >= 60)
                {
                    chuva = "as " + quando.ToString("HH") + "h (" + prob + "%)";
                    break;
                }
            }
            _climaCache = new Dictionary<string, object?>
            {
                ["temp"] = r["current"]!["temperature_2m"]!.GetValue<double>(),
                ["descricao"] = descricao,
                ["maxima"] = r["daily"]!["temperature_2m_max"]![0]!.GetValue<double>(),
                ["minima"] = r["daily"]!["temperature_2m_min"]![0]!.GetValue<double>(),
                ["chuva"] = chuva, ["lugar"] = cfg.Lugar,
            };
            _climaQuando = DateTime.Now;
            return _climaCache;
        }
        catch
        {
            // Plano B met.no, igual ao PowerShell.
            try
            {
                using var pedido = new HttpRequestMessage(HttpMethod.Get,
                    "https://api.met.no/weatherapi/locationforecast/2.0/compact?lat=" +
                    cfg.Latitude + "&lon=" + cfg.Longitude);
                pedido.Headers.UserAgent.ParseAdd("monitorzinho/1.0 (uso domestico)");
                var resp = Http.SendAsync(pedido).WaitAsync(TimeSpan.FromSeconds(8)).Result;
                var r = JsonNode.Parse(resp.Content.ReadAsStringAsync().Result)!.AsObject();
                var serie = r["properties"]!["timeseries"]!.AsArray();
                double temp = serie[0]!["data"]!["instant"]!["details"]!
                    ["air_temperature"]!.GetValue<double>();
                double max = temp, min = temp;
                var chuva = "";
                var limite = DateTime.UtcNow.AddHours(24);
                foreach (var ponto in serie)
                {
                    var quando = DateTime.Parse(ponto!["time"]!.GetValue<string>())
                        .ToUniversalTime();
                    if (quando > limite) break;
                    double t = ponto["data"]!["instant"]!["details"]!
                        ["air_temperature"]!.GetValue<double>();
                    max = Math.Max(max, t); min = Math.Min(min, t);
                    var prox = ponto["data"]!["next_1_hours"];
                    if (chuva == "" && prox != null &&
                        (prox["details"]?["precipitation_amount"]?.GetValue<double>() ?? 0) >= 0.5)
                        chuva = "as " + quando.ToLocalTime().ToString("HH") + "h";
                }
                var simbolo = serie[0]!["data"]!["next_1_hours"]?["summary"]?
                    ["symbol_code"]?.GetValue<string>() ?? "";
                var descricao = simbolo.StartsWith("clearsky") ? "Ceu limpo"
                    : simbolo.Contains("thunder") ? "Tempestade"
                    : simbolo.Contains("rain") ? "Chuva"
                    : simbolo.StartsWith("cloudy") ? "Nublado"
                    : simbolo.StartsWith("fog") ? "Neblina"
                    : "Parcialmente nublado";
                _climaCache = new Dictionary<string, object?>
                {
                    ["temp"] = temp, ["descricao"] = descricao,
                    ["maxima"] = max, ["minima"] = min,
                    ["chuva"] = chuva, ["lugar"] = cfg.Lugar,
                };
                _climaQuando = DateTime.Now;
                return _climaCache;
            }
            catch { }
            return _climaCache ?? new Dictionary<string, object?>
            {
                ["temp"] = null, ["descricao"] = "", ["maxima"] = null,
                ["minima"] = null, ["chuva"] = "",
            };
        }
    }

    public static (string? json, bool velho) ClimaTela()
    {
        if (DateTime.Now >= _climaTelaProxima)
        {
            var cfg = Ambiente.Config.Clima;
            try
            {
                var url = "https://api.open-meteo.com/v1/forecast?latitude=" + cfg.Latitude +
                    "&longitude=" + cfg.Longitude + "&timezone=auto" +
                    "&current=temperature_2m,is_day,weather_code,wind_speed_10m,uv_index" +
                    "&hourly=temperature_2m,weather_code,is_day,precipitation_probability&forecast_hours=7" +
                    "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&forecast_days=7";
                _climaTelaJson = Http.GetStringAsync(url)
                    .WaitAsync(TimeSpan.FromSeconds(5)).Result;
                _climaTelaVelho = false;
                _climaTelaProxima = DateTime.Now.AddMinutes(10);
            }
            catch (Exception ex)
            {
                _climaTelaVelho = true;
                _climaTelaProxima = DateTime.Now.AddMinutes(1);
                Ambiente.Log("clima tela: " + ex.Message);
            }
        }
        return (_climaTelaJson, _climaTelaVelho);
    }

    // ---------------- Gaming ----------------
    public static object Gaming()
    {
        var cfg = Ambiente.LerJsonLocal("gaming.json") as JsonObject;
        string[] Lista(string chave, string[] padrao) =>
            cfg?[chave] is JsonArray arr
                ? arr.Select(n => n?.GetValue<string>() ?? "").ToArray()
                : padrao;
        var soulNomes = Lista("soulframe",
            new[] { "Soulframe", "SoulframeClient", "Soulframe-Win64-Shipping" });
        var etsNomes = Lista("ets", new[] { "eurotrucks2" });
        var gtaTitulos = Lista("gtaTitulos",
            new[] { "Grand Theft Auto", "GTA VI", "GTA 6", "Xbox Cloud Gaming" });

        var processos = Process.GetProcesses();
        var nomes = new HashSet<string>(
            processos.Select(p => p.ProcessName), StringComparer.OrdinalIgnoreCase);
        bool gta = processos.Any(p =>
            !string.IsNullOrEmpty(p.MainWindowTitle) &&
            gtaTitulos.Any(t => p.MainWindowTitle.Contains(t,
                StringComparison.OrdinalIgnoreCase)));
        foreach (var p in processos) p.Dispose();
        return new
        {
            soulframe = new { rodando = soulNomes.Any(nomes.Contains), provavel = false },
            ets = new { rodando = etsNomes.Any(nomes.Contains), provavel = false },
            gta = new { rodando = gta, provavel = true },
        };
    }

    // ---------------- Creditos ----------------
    private static JsonObject GarantirCreditos()
    {
        var atual = Ambiente.LerJsonLocal("creditos.json") as JsonObject;
        if (atual != null) return atual;
        var semente = new JsonObject
        {
            ["mucia"] = new JsonObject
            {
                ["percentual"] = 20, ["fonte"] = "manual",
                ["atualizado"] = "2026-12-27", ["reset"] = "03/01 12:27",
            },
            ["gemini"] = new JsonObject
            {
                ["percentual"] = null, ["fonte"] = "sem leitura",
                ["atualizado"] = null, ["reset"] = null,
            },
            ["claude"] = new JsonObject
            {
                ["percentual"] = null, ["fonte"] = "sem leitura",
                ["atualizado"] = null, ["reset"] = null,
            },
        };
        try { Ambiente.GravarJsonLocal("creditos.json", semente); } catch { }
        return semente;
    }

    public static object Creditos()
    {
        var ias = GarantirCreditos();
        return new Dictionary<string, object?>
        {
            ["percentual"] = PercentualMucia(ias),
            ["mucia"] = ias["mucia"], ["gemini"] = ias["gemini"],
            ["claude"] = ias["claude"],
        };
    }

    private static int? PercentualMucia(JsonObject ias)
    {
        try { return ias["mucia"]?["percentual"]?.GetValue<int>(); }
        catch { return null; }
    }

    public static (bool ok, string mensagem) SalvarCredito(JsonObject dados)
    {
        try
        {
            var ia = (dados["ia"]?.GetValue<string>() ?? "").Trim().ToLowerInvariant();
            if (ia is not ("mucia" or "gemini" or "claude"))
                return (false, "ia desconhecida");
            var atual = GarantirCreditos();
            var item = atual[ia] as JsonObject ?? new JsonObject();
            if (dados["percentual"] != null)
                item["percentual"] = Math.Clamp(dados["percentual"]!.GetValue<int>(), 0, 100);
            item["fonte"] = "manual";
            item["atualizado"] = DateTime.Now.ToString("yyyy-MM-dd");
            if (dados["reset"] != null) item["reset"] = dados["reset"]!.DeepClone();
            atual[ia] = item;
            Ambiente.GravarJsonLocal("creditos.json", atual);
            return (true, "credito atualizado");
        }
        catch { return (false, "nao consegui salvar"); }
    }

    // ---------------- Atalhos / programas ----------------
    public static JsonNode Atalhos()
    {
        return Ambiente.LerJsonLocal("atalhos.json") ?? new JsonObject
        {
            ["grupos"] = new JsonArray(
                new[] { "Live", "Jogos", "Trabalho", "Pastas", "Ferramentas" }
                    .Select(nome => (JsonNode)new JsonObject
                    {
                        ["nome"] = nome, ["itens"] = new JsonArray(),
                    }).ToArray()),
        };
    }

    public static (bool ok, string mensagem) SalvarAtalhos(JsonObject dados)
    {
        try
        {
            if (dados["grupos"] == null) return (false, "dados invalidos");
            Ambiente.GravarJsonLocal("atalhos.json", dados);
            File.WriteAllText(Path.Combine(Ambiente.Pasta, "atalhos.js"),
                "window.ATALHOS_LOCAL = " + dados.ToJsonString() + ";");
            return (true, "atalhos salvos");
        }
        catch { return (false, "nao consegui salvar"); }
    }

    public static (bool ok, string mensagem) AbrirAtalho(string nome)
    {
        // So abre o que esta na lista local (atalhos.json): o tablet
        // manda o NOME, nunca um caminho de programa.
        try
        {
            var lista = Ambiente.LerJsonLocal("atalhos.json") as JsonObject;
            if (lista == null) return (false, "sem atalhos.json no notebook");
            foreach (var grupo in lista["grupos"]?.AsArray() ?? new JsonArray())
                foreach (var item in grupo?["itens"]?.AsArray() ?? new JsonArray())
                {
                    if ((item?["nome"]?.GetValue<string>() ?? "") != nome) continue;
                    var alvo = item?["alvo"]?.GetValue<string>() ?? "";
                    if (alvo == "") return (false, "atalho sem alvo");
                    Process.Start(new ProcessStartInfo(alvo) { UseShellExecute = true });
                    return (true, "abrindo " + nome);
                }
            return (false, "atalho nao encontrado");
        }
        catch { return (false, "nao consegui abrir"); }
    }

    public static object Programas()
    {
        var pastas = new[]
        {
            Path.Combine(Environment.GetFolderPath(
                Environment.SpecialFolder.ApplicationData),
                "Microsoft", "Windows", "Start Menu", "Programs"),
            Path.Combine(Environment.GetFolderPath(
                Environment.SpecialFolder.CommonApplicationData),
                "Microsoft", "Windows", "Start Menu", "Programs"),
            Environment.GetFolderPath(Environment.SpecialFolder.Desktop),
            Path.Combine(Environment.GetEnvironmentVariable("PUBLIC") ?? "", "Desktop"),
        };
        var vistos = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var lista = new List<(string nome, string alvo)>();
        foreach (var pasta in pastas)
        {
            if (!Directory.Exists(pasta)) continue;
            IEnumerable<string> arquivos;
            try
            {
                arquivos = Directory.EnumerateFiles(pasta, "*.lnk",
                    SearchOption.AllDirectories);
            }
            catch { continue; }
            foreach (var arq in arquivos)
            {
                var nome = Path.GetFileNameWithoutExtension(arq);
                var baixo = nome.ToLowerInvariant();
                if (baixo.Contains("desinstalar") || baixo.Contains("uninstall") ||
                    baixo.Contains("ajuda") || baixo.Contains("help") ||
                    baixo.Contains("readme")) continue;
                if (vistos.Add(nome)) lista.Add((nome, arq));
            }
        }
        return lista.OrderBy(x => x.nome).Select(x => new { x.nome, x.alvo }).ToList();
    }

    // ---------------- Eventos da live ----------------
    private static object? _eventosPlatCache;
    private static DateTime _eventosQuando = DateTime.MinValue;

    public static object Eventos()
    {
        var eventos = new List<JsonNode?>();
        try
        {
            var arq = Path.Combine(Ambiente.Pasta, "eventos.jsonl");
            if (File.Exists(arq))
                foreach (var linha in File.ReadLines(arq).TakeLast(30))
                {
                    try { eventos.Add(JsonNode.Parse(linha)); } catch { }
                }
        }
        catch { }

        if (_eventosPlatCache != null &&
            (DateTime.Now - _eventosQuando).TotalSeconds < 60)
            return new { eventos, plataformas = _eventosPlatCache };

        var twitch = new Dictionary<string, object?>
            { ["estado"] = "sem leitura", ["espectadores"] = null };
        var youtube = new Dictionary<string, object?>
            { ["estado"] = "sem leitura", ["espectadores"] = null };
        try
        {
            var up = Http.GetStringAsync("https://decapi.me/twitch/uptime/" +
                Ambiente.Config.CanalTwitch).WaitAsync(TimeSpan.FromSeconds(4)).Result;
            if (up.Contains("offline") || up.Contains("not live"))
                twitch["estado"] = "offline";
            else
            {
                twitch["estado"] = "ao vivo";
                try
                {
                    var viewers = Http.GetStringAsync(
                        "https://decapi.me/twitch/viewercount/" +
                        Ambiente.Config.CanalTwitch)
                        .WaitAsync(TimeSpan.FromSeconds(4)).Result;
                    twitch["espectadores"] = int.Parse(
                        new string(viewers.Where(char.IsDigit).ToArray()));
                }
                catch { }
            }
        }
        catch { }
        try
        {
            var html = Http.GetStringAsync("https://www.youtube.com/" +
                Ambiente.Config.CanalYoutube + "/live")
                .WaitAsync(TimeSpan.FromSeconds(5)).Result;
            if (html.Contains("\"isLiveNow\":true")) youtube["estado"] = "ao vivo";
            else if (html.Contains("isLive")) youtube["estado"] = "offline";
        }
        catch { }

        _eventosPlatCache = new
        {
            twitch, youtube,
            tiktok = new { estado = "sem leitura", espectadores = (int?)null },
            egame = new { estado = "sem leitura", espectadores = (int?)null },
        };
        _eventosQuando = DateTime.Now;
        return new { eventos, plataformas = _eventosPlatCache };
    }

    // ---------------- Voz (ponte transitoria) ----------------
    private static DateTime _vozOuvindoAte = DateTime.MinValue;

    public static object VozStatus()
    {
        return Ambiente.LerJsonLocal("voz-status.json") ?? new JsonObject
        {
            ["estado"] = "pronto", ["mensagem"] = "toca e fala um comando",
            ["acao"] = null, ["tela"] = null,
        };
    }

    public static (bool ok, string mensagem) IniciarVoz()
    {
        // A escuta ainda e o voz.ps1 (System.Speech). Ponte explicita
        // e desligavel no config.json; migrar para o agente e a
        // proxima frente, junto do reconhecedor pt-BR.
        if (!Ambiente.Config.PonteVozPowerShell)
            return (false, "assistente de voz ainda nao migrou para o agente");
        if (DateTime.Now < _vozOuvindoAte) return (false, "ja estou ouvindo");
        var script = Path.Combine(Ambiente.Pasta, "voz.ps1");
        if (!File.Exists(script)) return (false, "voz.ps1 ausente");
        try
        {
            Ambiente.GravarJsonLocal("voz-status.json", new JsonObject
            {
                ["estado"] = "ouvindo", ["mensagem"] = "fala ai",
                ["acao"] = null, ["tela"] = null,
                ["quando"] = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"),
            });
        }
        catch { }
        _vozOuvindoAte = DateTime.Now.AddSeconds(15);
        try
        {
            Process.Start(new ProcessStartInfo("powershell.exe",
                "-NoProfile -ExecutionPolicy Bypass -File \"" + script +
                "\" -Porta " + Ambiente.Config.Porta)
            {
                UseShellExecute = false, CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden,
            });
            return (true, "ouvindo");
        }
        catch
        {
            _vozOuvindoAte = DateTime.MinValue;
            return (false, "nao consegui iniciar a escuta");
        }
    }
}

public static class Teclas
{
    [DllImport("user32.dll")]
    private static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")]
    private static extern uint MapVirtualKey(uint codigo, uint tipo);

    public static void Media(byte codigo)
    {
        keybd_event(codigo, 0, 1, UIntPtr.Zero); // extended
        Thread.Sleep(50);
        keybd_event(codigo, 0, 3, UIntPtr.Zero); // extended + keyup
    }

    public static void Apertar(int codigo, int ms = 180)
    {
        var scan = (byte)MapVirtualKey((uint)codigo, 0);
        keybd_event((byte)codigo, scan, 0, UIntPtr.Zero);
        Thread.Sleep(ms);
        keybd_event((byte)codigo, scan, 2, UIntPtr.Zero);
    }

    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr janela, out uint pid);
}
