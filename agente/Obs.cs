using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MonitorzinhoAgente;

// OBS via obs-websocket v5, conexao curta com cache de 4s — mesmo
// comportamento e mesmo JSON do servidor.ps1. Sem ToggleStream:
// comecar/parar live nunca sai do tablet.
public static class Obs
{
    private static (string host, int porta, string senha) Config()
    {
        var dados = Ambiente.LerJsonLocal("obs.json") as JsonObject;
        if (dados == null)
        {
            try
            {
                Ambiente.GravarJsonLocal("obs.json", new JsonObject
                {
                    ["host"] = "127.0.0.1", ["porta"] = 4455, ["senha"] = "",
                });
            }
            catch { }
            return ("127.0.0.1", 4455, "");
        }
        return (
            dados["host"]?.GetValue<string>() ?? "127.0.0.1",
            dados["porta"]?.GetValue<int>() ?? 4455,
            dados["senha"]?.GetValue<string>() ?? "");
    }

    private static string Sha256Base64(string texto) =>
        Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(texto)));

    // Pedidos: (tipo, dados) -> tipo -> responseData. Erro vira
    // dicionario com __erro = fechado|senha.
    private static Dictionary<string, JsonNode?> Pedidos(
        List<(string tipo, JsonObject? dados)> pedidos)
    {
        var (host, porta, senha) = Config();
        try
        {
            using var ws = new ClientWebSocket();
            using var limite = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            ws.ConnectAsync(new Uri("ws://" + host + ":" + porta), limite.Token)
                .WaitAsync(TimeSpan.FromSeconds(3)).Wait();

            var hello = Receber(ws, limite.Token);
            var identify = new JsonObject
            {
                ["op"] = 1,
                ["d"] = new JsonObject { ["rpcVersion"] = 1 },
            };
            var auth = hello?["d"]?["authentication"] as JsonObject;
            if (auth != null)
            {
                if (string.IsNullOrEmpty(senha))
                    return new() { ["__erro"] = "senha" };
                var segredo = Sha256Base64(senha +
                    (auth["salt"]?.GetValue<string>() ?? ""));
                identify["d"]!["authentication"] = Sha256Base64(segredo +
                    (auth["challenge"]?.GetValue<string>() ?? ""));
            }
            Enviar(ws, identify, limite.Token);
            var identified = Receber(ws, limite.Token);
            if (identified?["op"]?.GetValue<int>() != 2)
                return new() { ["__erro"] = "senha" };

            var respostas = new Dictionary<string, JsonNode?>();
            int seq = 0;
            foreach (var (tipo, dados) in pedidos)
            {
                var id = "m" + (++seq);
                var msg = new JsonObject
                {
                    ["op"] = 6,
                    ["d"] = new JsonObject
                    {
                        ["requestType"] = tipo, ["requestId"] = id,
                    },
                };
                if (dados != null) msg["d"]!["requestData"] = dados;
                Enviar(ws, msg, limite.Token);
                // Le ate a resposta deste pedido (eventos op=5 sao pulados).
                for (int tentativas = 0; tentativas < 20; tentativas++)
                {
                    var resp = Receber(ws, limite.Token);
                    if (resp?["op"]?.GetValue<int>() == 7 &&
                        resp["d"]?["requestId"]?.GetValue<string>() == id)
                    {
                        respostas[tipo] = resp["d"]?["responseData"]?.DeepClone();
                        break;
                    }
                }
            }
            return respostas;
        }
        catch
        {
            return new() { ["__erro"] = "fechado" };
        }
    }

    private static void Enviar(ClientWebSocket ws, JsonObject obj,
        CancellationToken token)
    {
        var bytes = Encoding.UTF8.GetBytes(obj.ToJsonString());
        ws.SendAsync(bytes, WebSocketMessageType.Text, true, token)
            .WaitAsync(TimeSpan.FromSeconds(3)).Wait();
    }

    private static JsonObject? Receber(ClientWebSocket ws, CancellationToken token)
    {
        var buffer = new byte[65536];
        using var ms = new MemoryStream();
        while (true)
        {
            var r = ws.ReceiveAsync(buffer, token)
                .WaitAsync(TimeSpan.FromSeconds(3)).Result;
            ms.Write(buffer, 0, r.Count);
            if (r.EndOfMessage) break;
        }
        return JsonNode.Parse(Encoding.UTF8.GetString(ms.ToArray())) as JsonObject;
    }

    private static object? _cache;
    private static DateTime _quando = DateTime.MinValue;

    public static object Estado()
    {
        if (_cache != null && (DateTime.Now - _quando).TotalSeconds < 4)
            return _cache;
        var r = Pedidos(new()
        {
            ("GetSceneList", null), ("GetStreamStatus", null),
            ("GetRecordStatus", null), ("GetInputList", null),
        });
        object estado;
        if (r.TryGetValue("__erro", out var erro))
        {
            var tipo = erro?.GetValue<string>() ?? "fechado";
            estado = new Dictionary<string, object?>
            {
                ["conectado"] = false, ["estado"] = tipo,
                ["mensagem"] = tipo == "senha"
                    ? "OBS pede senha: preencha obs.json no notebook"
                    : "OBS fechado ou websocket desligado",
                ["cenaAtual"] = "", ["cenas"] = Array.Empty<string>(),
                ["stream"] = false, ["gravando"] = false,
                ["entradas"] = Array.Empty<object>(),
            };
        }
        else
        {
            var cenas = new List<string>();
            var atual = "";
            if (r.TryGetValue("GetSceneList", out var lista) && lista != null)
            {
                atual = lista["currentProgramSceneName"]?.GetValue<string>() ?? "";
                foreach (var cena in lista["scenes"]?.AsArray() ?? new JsonArray())
                    cenas.Add(cena?["sceneName"]?.GetValue<string>() ?? "");
                cenas.Reverse();
            }
            var entradas = new List<object>();
            if (r.TryGetValue("GetInputList", out var inputs) &&
                inputs?["inputs"] is JsonArray arr)
            {
                foreach (var inp in arr)
                {
                    var nome = inp?["inputName"]?.GetValue<string>() ?? "";
                    if (nome == "") continue;
                    var rv = Pedidos(new()
                    {
                        ("GetInputVolume", new JsonObject { ["inputName"] = nome }),
                        ("GetInputMute", new JsonObject { ["inputName"] = nome }),
                    });
                    if (rv.ContainsKey("__erro")) continue;
                    entradas.Add(new
                    {
                        nome,
                        volume = rv.TryGetValue("GetInputVolume", out var v)
                            ? v?["inputVolumeMul"]?.GetValue<double>() ?? 0 : 0,
                        mudo = rv.TryGetValue("GetInputMute", out var m) &&
                            (m?["inputMuted"]?.GetValue<bool>() ?? false),
                    });
                }
            }
            estado = new Dictionary<string, object?>
            {
                ["conectado"] = true, ["estado"] = "ok",
                ["cenaAtual"] = atual, ["cenas"] = cenas,
                ["stream"] = r.TryGetValue("GetStreamStatus", out var s) &&
                    (s?["outputActive"]?.GetValue<bool>() ?? false),
                ["gravando"] = r.TryGetValue("GetRecordStatus", out var g) &&
                    (g?["outputActive"]?.GetValue<bool>() ?? false),
                ["entradas"] = entradas,
            };
        }
        _cache = estado;
        _quando = DateTime.Now;
        return estado;
    }

    public static (bool ok, string mensagem) Executar(JsonObject dados)
    {
        var acao = (dados["acao"]?.GetValue<string>() ?? "").Trim().ToLowerInvariant();
        // Whitelist fechada: cena/volume/mudo. Nada de stream.
        if (acao == "cena")
        {
            var cena = dados["cena"]?.GetValue<string>() ?? "";
            var estado = Estado() as Dictionary<string, object?>;
            var cenas = estado?["cenas"] as List<string> ?? new List<string>();
            if (!cenas.Contains(cena)) return (false, "cena desconhecida");
            var r = Pedidos(new()
            {
                ("SetCurrentProgramScene",
                    new JsonObject { ["sceneName"] = cena }),
            });
            return r.ContainsKey("__erro")
                ? (false, "OBS nao respondeu") : (true, "ok");
        }
        if (acao is "volume" or "mudo")
        {
            var nome = dados["nome"]?.GetValue<string>() ?? "";
            // Confirma a entrada existe antes de mexer.
            var atual = Pedidos(new()
            {
                ("GetInputVolume", new JsonObject { ["inputName"] = nome }),
            });
            if (atual.ContainsKey("__erro") ||
                !atual.TryGetValue("GetInputVolume", out var vol) || vol == null)
                return (false, "entrada desconhecida");
            Dictionary<string, JsonNode?> r;
            if (acao == "volume")
            {
                double nivel = (vol["inputVolumeMul"]?.GetValue<double>() ?? 0) +
                    (dados["delta"]?.GetValue<double>() ?? 0);
                r = Pedidos(new()
                {
                    ("SetInputVolume", new JsonObject
                    {
                        ["inputName"] = nome,
                        ["inputVolumeMul"] = Math.Clamp(nivel, 0, 1),
                    }),
                });
            }
            else
            {
                r = Pedidos(new()
                {
                    ("SetInputMute", new JsonObject
                    {
                        ["inputName"] = nome,
                        ["inputMuted"] = dados["mudo"]?.GetValue<bool>() ?? false,
                    }),
                });
            }
            _cache = null;
            return r.ContainsKey("__erro")
                ? (false, "OBS nao respondeu") : (true, "ok");
        }
        return (false, "acao desconhecida");
    }
}
