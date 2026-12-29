using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MonitorzinhoAgente;

// Monitorzinho Agente v1 — substitui o servidor.ps1 (PowerShell de uma
// thread so, causa do delay dos botoes e do polling empilhado).
// Serve a MESMA descanso.html e os MESMOS endpoints /api/* da v9.56,
// na mesma porta 8765, para o tablet antigo nao perceber a troca.
// Diferencas: varias conexoes ao mesmo tempo, tempo real por SSE
// (/api/tempo-real), descoberta mDNS (_monitorzinho._tcp) e
// configuracao fora do codigo (config.json local, fora do GitHub).
// Sem PIN por decisao do Ueslei (2026-12-29): rede de casa aberta,
// nunca expor a porta no roteador.

public sealed class Config
{
    public int Porta { get; set; } = 8765;
    public string Nome { get; set; } = "monitorzinho";
    public string CanalTwitch { get; set; } = "weelziin";
    public string CanalYoutube { get; set; } = "@WeelZiinYT";
    public bool Mdns { get; set; } = true;
    public ClimaConfig Clima { get; set; } = new();
    // Ponte transitoria: assistente de voz ainda e o voz.ps1.
    // Desligar quando a voz migrar para o agente.
    public bool PonteVozPowerShell { get; set; } = true;
}

public sealed class ClimaConfig
{
    public string Latitude { get; set; } = "-23.55";
    public string Longitude { get; set; } = "-46.63";
    public string Lugar { get; set; } = "Sao Paulo";
}

public static class Ambiente
{
    public static readonly string Pasta = AppContext.BaseDirectory.TrimEnd('\\', '/');
    public static Config Config { get; private set; } = new();
    public const string Versao = "agente-1.0.0";

    public static void CarregarConfig()
    {
        var caminho = Path.Combine(Pasta, "config.json");
        try
        {
            if (File.Exists(caminho))
            {
                var lida = JsonSerializer.Deserialize<Config>(
                    File.ReadAllText(caminho),
                    new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
                if (lida != null) Config = lida;
            }
            else
            {
                // Primeira abertura: cria config.json editavel ao lado do exe.
                // Migra a localizacao antiga (localizacao.txt) se existir.
                MigrarLocalizacaoAntiga();
                SalvarConfig();
            }
        }
        catch (Exception ex) { Log("config: " + ex.Message); }
        if (Config.Porta <= 0 || Config.Porta > 65535) Config.Porta = 8765;
    }

    private static void MigrarLocalizacaoAntiga()
    {
        try
        {
            var arq = Path.Combine(Pasta, "localizacao.txt");
            if (!File.Exists(arq)) return;
            var linhas = File.ReadAllLines(arq);
            if (linhas.Length >= 2)
            {
                Config.Clima.Latitude = linhas[0].Trim();
                Config.Clima.Longitude = linhas[1].Trim();
                if (linhas.Length >= 3) Config.Clima.Lugar = linhas[2].Trim();
            }
        }
        catch { }
    }

    private static void SalvarConfig()
    {
        try
        {
            File.WriteAllText(Path.Combine(Pasta, "config.json"),
                JsonSerializer.Serialize(Config,
                    new JsonSerializerOptions { WriteIndented = true }));
        }
        catch { }
    }

    private static readonly object TravaLog = new();
    public static void Log(string mensagem)
    {
        try
        {
            lock (TravaLog)
                File.AppendAllText(Path.Combine(Pasta, "agente.log"),
                    DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + mensagem + "\r\n");
        }
        catch { }
    }

    public static JsonNode? LerJsonLocal(string nome)
    {
        try
        {
            var arq = Path.Combine(Pasta, nome);
            if (!File.Exists(arq)) return null;
            return JsonNode.Parse(File.ReadAllText(arq));
        }
        catch { return null; }
    }

    public static void GravarJsonLocal(string nome, JsonNode dados)
    {
        File.WriteAllText(Path.Combine(Pasta, nome),
            dados.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
    }
}

internal static class Program
{
    [STAThread]
    private static void Main(string[] args)
    {
        Ambiente.CarregarConfig();
        var servidor = new ServidorHttp();
        try
        {
            servidor.Iniciar();
        }
        catch (Exception ex)
        {
            Ambiente.Log("nao consegui abrir a porta: " + ex.Message);
            MessageBox.Show(
                "Nao consegui abrir a porta " + Ambiente.Config.Porta + ".\n" +
                "Provavelmente o monitorzinho antigo (PowerShell) ainda esta rodando.\n" +
                "Feche ele e abra o agente de novo.\n\nDetalhe: " + ex.Message,
                "Monitorzinho Agente", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }

        Mdns? mdns = null;
        if (Ambiente.Config.Mdns)
        {
            try { mdns = new Mdns(Ambiente.Config.Nome, Ambiente.Config.Porta); mdns.Iniciar(); }
            catch (Exception ex) { Ambiente.Log("mDNS nao subiu: " + ex.Message); }
        }

        Ambiente.Log("no ar na porta " + Ambiente.Config.Porta +
                     " (" + Ambiente.Versao + ", processo " + Environment.ProcessId + ")");

        // Modo console para teste: MonitorzinhoAgente.exe --console
        if (args.Contains("--console"))
        {
            Console.WriteLine("Monitorzinho Agente no ar: http://127.0.0.1:" +
                              Ambiente.Config.Porta + "/descanso.html");
            Console.WriteLine("Enter para sair.");
            Console.ReadLine();
            mdns?.Dispose();
            servidor.Parar();
            return;
        }

        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using var bandeja = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "Monitorzinho Agente (porta " + Ambiente.Config.Porta + ")",
            Visible = true,
        };
        var menu = new ContextMenuStrip();
        menu.Items.Add("Abrir pagina do monitorzinho", null, (_, _) =>
            Process.Start(new ProcessStartInfo(
                "http://127.0.0.1:" + Ambiente.Config.Porta + "/descanso.html")
            { UseShellExecute = true }));
        menu.Items.Add("Abrir pasta (config.json fica aqui)", null, (_, _) =>
            Process.Start(new ProcessStartInfo(Ambiente.Pasta) { UseShellExecute = true }));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Sair", null, (_, _) => Application.Exit());
        bandeja.ContextMenuStrip = menu;
        bandeja.DoubleClick += (_, _) =>
            Process.Start(new ProcessStartInfo(
                "http://127.0.0.1:" + Ambiente.Config.Porta + "/descanso.html")
            { UseShellExecute = true });

        Application.Run();
        bandeja.Visible = false;
        mdns?.Dispose();
        servidor.Parar();
    }
}
