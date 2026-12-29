using System.Diagnostics;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Text.Json.Nodes;

namespace MonitorzinhoAgente;

// ETS2: botoes com trava de foco + comando expirado morre (regra do
// freio de mao que executou atrasado) e telemetria do plugin SCS
// (memoria compartilhada SCSTelemetry, revisao 12) — mesmos offsets
// e mesmo JSON da v9.56.
public static class Ets
{
    private static Dictionary<string, int> Tabela()
    {
        var padrao = new Dictionary<string, int>
        {
            ["motor"] = 0x45, ["freio"] = 0x20, ["luzes"] = 0x4C,
            ["farol"] = 0x4B, ["limpador"] = 0x50, ["buzina"] = 0x48,
            ["reboque"] = 0x54, ["camera"] = 0x39, // 9; C e piloto automatico
        };
        var dados = Ambiente.LerJsonLocal("ets.json") as JsonObject;
        if (dados == null)
        {
            try
            {
                var obj = new JsonObject();
                foreach (var par in padrao) obj[par.Key] = par.Value;
                Ambiente.GravarJsonLocal("ets.json", obj);
            }
            catch { }
            return padrao;
        }
        foreach (var chave in padrao.Keys.ToList())
        {
            try
            {
                if (dados[chave] != null) padrao[chave] = dados[chave]!.GetValue<int>();
            }
            catch { }
        }
        if (padrao["camera"] == 0x43) padrao["camera"] = 0x39;
        return padrao;
    }

    public static bool EmFoco()
    {
        try
        {
            var janela = Teclas.GetForegroundWindow();
            if (janela == IntPtr.Zero) return false;
            Teclas.GetWindowThreadProcessId(janela, out var pid);
            if (pid == 0) return false;
            using var proc = Process.GetProcessById((int)pid);
            return proc.ProcessName == "eurotrucks2";
        }
        catch { return false; }
    }

    public static (bool ok, string mensagem, bool foco) Executar(
        string acao, long enviadoEm)
    {
        var tabela = Tabela();
        if (!tabela.TryGetValue(acao, out var codigo))
            return (false, "acao desconhecida", EmFoco());
        if (enviadoEm > 0)
        {
            long agora = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            if (agora - enviadoEm > 1500 || enviadoEm - agora > 60000)
                return (false, "comando expirado, descartado", EmFoco());
        }
        if (!EmFoco())
            return (false, "ETS2 nao esta em foco no PC", false);
        try
        {
            Teclas.Apertar(codigo, 180);
            return (true, "ok", true);
        }
        catch { return (false, "falha ao apertar a tecla", true); }
    }

    private static object? _cache;
    private static DateTime _quando = DateTime.MinValue;
    private static string _ultimoErro = "";

    private static void RegistrarErro(string texto)
    {
        if (texto == _ultimoErro) return;
        _ultimoErro = texto;
        try
        {
            File.AppendAllText(Path.Combine(Ambiente.Pasta, "ets-erro.txt"),
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " " + texto + "\r\n");
        }
        catch { }
    }

    public static object Telemetria()
    {
        if (_cache != null && (DateTime.Now - _quando).TotalMilliseconds < 400)
            return _cache;
        bool foco = EmFoco();
        var resultado = new Dictionary<string, object?>
        {
            ["ativo"] = false, ["foco"] = foco, ["jogoRodando"] = false,
        };
        byte[]? b = null;
        Exception? ultimoErro = null;
        var nomeUsado = "";
        foreach (var nome in new[] { @"Local\SCSTelemetry", "SCSTelemetry" })
        {
            try
            {
                using var mmf = MemoryMappedFile.OpenExisting(
                    nome, MemoryMappedFileRights.Read);
                using var view = mmf.CreateViewAccessor(
                    0, 6144, MemoryMappedFileAccess.Read);
                b = new byte[6144];
                view.ReadArray(0, b, 0, 6144);
                nomeUsado = nome;
                ultimoErro = null;
                break;
            }
            catch (Exception ex) { ultimoErro = ex; b = null; }
        }

        if (b == null)
        {
            bool jogo = Process.GetProcessesByName("eurotrucks2").Length > 0;
            resultado["jogoRodando"] = jogo;
            var tipo = ultimoErro?.GetType().Name ?? "Erro";
            if (tipo.Contains("FileNotFound") || tipo.Contains("DirectoryNotFound"))
            {
                resultado["motivo"] = jogo
                    ? "jogo aberto, plugin nao publicou telemetria" : "jogo fechado";
                resultado["detalhe"] =
                    "memoria SCSTelemetry nao existe: plugin nao carregou ou SDK nao aceito";
            }
            else
            {
                resultado["motivo"] = "erro lendo telemetria";
                var msg = ultimoErro?.Message ?? "";
                if (msg.Length > 140) msg = msg[..140];
                resultado["detalhe"] = tipo + ": " + msg;
            }
            RegistrarErro(tipo + ": " + (ultimoErro?.Message ?? "") +
                          " | jogoRodando=" + jogo);
        }
        else
        {
            resultado["jogoRodando"] = true;
            uint rev = BitConverter.ToUInt32(b, 40);
            if (b[0] == 0)
            {
                resultado["motivo"] = "plugin carregado, mas SDK inativo";
                resultado["detalhe"] =
                    "aceite o aviso de recursos avancados do SDK ao abrir o jogo";
                RegistrarErro("sdkActive=0 rev=" + rev + " nome=" + nomeUsado);
            }
            else if (rev != 12)
            {
                resultado["motivo"] = "revisao do plugin incompativel";
                resultado["detalhe"] = "revisao lida " + rev + ", esperada 12";
                RegistrarErro("rev=" + rev + " nome=" + nomeUsado);
            }
            else
            {
                float F(int o) => BitConverter.ToSingle(b, o);
                string Txt(int o)
                {
                    int fim = o;
                    while (fim < o + 64 && b[fim] != 0) fim++;
                    return fim == o ? "" : Encoding.UTF8.GetString(b, o, fim - o);
                }
                double dano = Math.Max(Math.Max(F(1036), F(1040)),
                    Math.Max(F(1044), Math.Max(F(1048), F(1052))));
                resultado = new Dictionary<string, object?>
                {
                    ["ativo"] = true, ["foco"] = foco, ["jogoRodando"] = true,
                    ["pausado"] = b[4] != 0,
                    ["velocidadeKmh"] = Math.Round(F(948) * 3.6, 1),
                    ["rpm"] = Math.Round(F(952)), ["rpmMax"] = Math.Round(F(740)),
                    ["marcha"] = BitConverter.ToInt32(b, 508),
                    ["combustivel"] = Math.Round(F(1000), 1),
                    ["combustivelCap"] = Math.Round(F(704), 1),
                    ["motor"] = b[1576] != 0, ["eletrica"] = b[1575] != 0,
                    ["freio"] = b[1566] != 0,
                    ["luzes"] = b[1582] != 0 || b[1583] != 0,
                    ["farolAlto"] = b[1584] != 0,
                    ["lanterna"] = b[1582] != 0, ["farolBaixo"] = b[1583] != 0,
                    ["luzNivel"] = b[1584] != 0 ? 3 : b[1583] != 0 ? 2
                        : b[1582] != 0 ? 1 : 0,
                    ["setaEsq"] = b[1580] != 0, ["setaDir"] = b[1581] != 0,
                    ["limpador"] = b[1577] != 0, ["reboque"] = b[6080] != 0,
                    ["dano"] = Math.Round(dano, 3),
                    ["caminhao"] = (Txt(2364) + " " + Txt(2492)).Trim(),
                    ["carga"] = Txt(2620), ["destino"] = Txt(2748),
                    ["posX"] = Math.Round(BitConverter.ToDouble(b, 2200), 1),
                    ["posZ"] = Math.Round(BitConverter.ToDouble(b, 2216), 1),
                };
                _ultimoErro = "";
            }
        }
        _cache = resultado;
        _quando = DateTime.Now;
        return resultado;
    }
}
