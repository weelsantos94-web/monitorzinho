using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MonitorzinhoAgente;

// HTTP proprio sobre TcpListener (igual ao servidor.ps1: sem precisar
// de administrador nem reserva de URL), mas cada conexao numa tarefa
// separada. No PowerShell um pedido lento (clima, OBS) travava todos
// os outros atras dele — era o delay dos botoes do ETS.
public sealed class ServidorHttp
{
    private TcpListener? _ouvinte;
    private readonly CancellationTokenSource _parar = new();

    private static readonly HashSet<string> ArquivosProibidos = new(StringComparer.OrdinalIgnoreCase)
    {
        // Dados locais: nunca servidos, nunca vao pro GitHub.
        "config.json", "creditos.json", "ets.json", "voz-status.json",
        "atalhos.json", "album.txt", "localizacao.txt", "creditos.txt",
        "obs.json", "eventos.jsonl", "gaming.json", "agente.log",
        "ets-erro.txt", "atualizacao.log", "mapa.jpg",
    };

    private static readonly Dictionary<string, string> Tipos = new(StringComparer.OrdinalIgnoreCase)
    {
        [".html"] = "text/html; charset=utf-8",
        [".htm"] = "text/html; charset=utf-8",
        [".js"] = "application/javascript; charset=utf-8",
        [".css"] = "text/css; charset=utf-8",
        [".json"] = "application/json; charset=utf-8",
        [".jpg"] = "image/jpeg", [".jpeg"] = "image/jpeg",
        [".png"] = "image/png", [".gif"] = "image/gif",
        [".webp"] = "image/webp", [".svg"] = "image/svg+xml",
        [".ico"] = "image/x-icon",
        [".mp3"] = "audio/mpeg", [".ogg"] = "audio/ogg", [".wav"] = "audio/wav",
    };

    public void Iniciar()
    {
        _ouvinte = new TcpListener(IPAddress.Any, Ambiente.Config.Porta);
        _ouvinte.Start();
        _ = Task.Run(AceitarLoop);
    }

    public void Parar()
    {
        _parar.Cancel();
        try { _ouvinte?.Stop(); } catch { }
    }

    private async Task AceitarLoop()
    {
        while (!_parar.IsCancellationRequested)
        {
            TcpClient cliente;
            try { cliente = await _ouvinte!.AcceptTcpClientAsync(_parar.Token); }
            catch { break; }
            _ = Task.Run(() => Atender(cliente));
        }
    }

    private sealed record Pedido(string Metodo, string Caminho, string Corpo);

    private static Pedido? LerPedido(NetworkStream stream)
    {
        // Le cabecalho ate \r\n\r\n (max 64 KB), depois o corpo pelo
        // Content-Length. Pedido quebrado = null, nao derruba nada.
        var buffer = new List<byte>();
        var pedaco = new byte[4096];
        int fimCabecalho = -1;
        while (buffer.Count < 65536)
        {
            int lidos = stream.Read(pedaco, 0, pedaco.Length);
            if (lidos <= 0) return null;
            for (int i = 0; i < lidos; i++) buffer.Add(pedaco[i]);
            fimCabecalho = AcharFimCabecalho(buffer);
            if (fimCabecalho >= 0) break;
        }
        if (fimCabecalho < 0) return null;

        var cabecalho = Encoding.ASCII.GetString(buffer.Take(fimCabecalho).ToArray());
        var linhas = cabecalho.Split("\r\n");
        var partes = linhas[0].Split(' ');
        if (partes.Length < 2) return null;
        var metodo = partes[0].ToUpperInvariant();
        var caminho = Uri.UnescapeDataString(partes[1].Split('?')[0]);

        int tamanhoCorpo = 0;
        foreach (var linha in linhas.Skip(1))
        {
            var idx = linha.IndexOf(':');
            if (idx > 0 && linha[..idx].Trim().Equals("Content-Length",
                    StringComparison.OrdinalIgnoreCase))
                int.TryParse(linha[(idx + 1)..].Trim(), out tamanhoCorpo);
        }
        if (tamanhoCorpo < 0 || tamanhoCorpo > 1048576) return null;

        var corpo = new List<byte>(buffer.Skip(fimCabecalho + 4));
        while (corpo.Count < tamanhoCorpo)
        {
            int lidos = stream.Read(pedaco, 0,
                Math.Min(pedaco.Length, tamanhoCorpo - corpo.Count));
            if (lidos <= 0) break;
            for (int i = 0; i < lidos; i++) corpo.Add(pedaco[i]);
        }
        return new Pedido(metodo, caminho,
            Encoding.UTF8.GetString(corpo.Take(tamanhoCorpo).ToArray()));
    }

    private static int AcharFimCabecalho(List<byte> b)
    {
        for (int i = 0; i + 3 < b.Count; i++)
            if (b[i] == '\r' && b[i + 1] == '\n' && b[i + 2] == '\r' && b[i + 3] == '\n')
                return i;
        return -1;
    }

    private void Atender(TcpClient cliente)
    {
        try
        {
            cliente.ReceiveTimeout = 10000;
            cliente.SendTimeout = 10000;
            using var stream = cliente.GetStream();
            var pedido = LerPedido(stream);
            if (pedido == null) return;
            Rotear(stream, pedido);
        }
        catch (Exception ex)
        {
            Ambiente.Log("pedido falhou: " + ex.GetType().Name + " " + ex.Message);
        }
        finally { try { cliente.Close(); } catch { } }
    }

    private static void Responder(NetworkStream stream, int codigo, string tipo,
        byte[] corpo, string extras = "")
    {
        var cabecalho = "HTTP/1.1 " + codigo + " OK\r\n" +
            "Content-Type: " + tipo + "\r\n" +
            "Content-Length: " + corpo.Length + "\r\n" +
            "Cache-Control: no-cache\r\n" +
            "Connection: close\r\n" + extras + "\r\n";
        var bytesCab = Encoding.ASCII.GetBytes(cabecalho);
        stream.Write(bytesCab, 0, bytesCab.Length);
        if (corpo.Length > 0) stream.Write(corpo, 0, corpo.Length);
        stream.Flush();
    }

    private static void Json(NetworkStream stream, int codigo, object dados) =>
        Responder(stream, codigo, "application/json; charset=utf-8",
            Encoding.UTF8.GetBytes(JsonSerializer.Serialize(dados)));

    private static JsonObject CorpoJson(Pedido p)
    {
        try { return JsonNode.Parse(p.Corpo) as JsonObject ?? new JsonObject(); }
        catch { return new JsonObject(); }
    }

    private static string Texto(JsonObject o, string chave)
    {
        try { return o[chave]?.GetValue<string>()?.Trim() ?? ""; }
        catch { return ""; }
    }

    private void Rotear(NetworkStream stream, Pedido p)
    {
        var c = p.Caminho;
        bool get = p.Metodo == "GET", post = p.Metodo == "POST";

        if (get && c == "/api/agente")
        { Json(stream, 200, new { ok = true, versao = Ambiente.Versao, porta = Ambiente.Config.Porta, nome = Ambiente.Config.Nome }); return; }
        if (get && c == "/api/tempo-real") { TempoReal(stream); return; }
        if (get && c == "/tempo-real.js")
        { Responder(stream, 200, Tipos[".js"], Encoding.UTF8.GetBytes(TempoRealJs)); return; }

        if (get && c == "/api/clima") { Json(stream, 200, Estado.Clima()); return; }
        if (get && c == "/api/clima/tela")
        {
            var (json, velho) = Estado.ClimaTela();
            if (json == null) Json(stream, 503, new { erro = "sem dados" });
            else Responder(stream, 200, "application/json; charset=utf-8",
                Encoding.UTF8.GetBytes(json), velho ? "X-Desatualizado: 1\r\n" : "");
            return;
        }
        if (get && c == "/api/musica") { Json(stream, 200, Estado.Musica()); return; }
        if (post && c == "/api/musica/comando")
        {
            var r = Estado.ComandoMusica(Texto(CorpoJson(p), "comando").ToLowerInvariant());
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (post && c == "/api/spotify/abrir")
        {
            var r = Estado.AbrirSpotify();
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (get && c == "/api/pc") { Json(stream, 200, Estado.Pc()); return; }
        if (get && c == "/api/gaming") { Json(stream, 200, Estado.Gaming()); return; }
        if (get && c == "/api/ets") { Json(stream, 200, new { foco = Ets.EmFoco() }); return; }
        if (get && c == "/api/ets/telemetria") { Json(stream, 200, Ets.Telemetria()); return; }
        if (post && c == "/api/ets")
        {
            var corpo = CorpoJson(p);
            long enviado = 0;
            try { enviado = corpo["enviadoEm"]?.GetValue<long>() ?? 0; } catch { }
            var r = Ets.Executar(Texto(corpo, "acao").ToLowerInvariant(), enviado);
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem, foco = r.foco });
            return;
        }
        if (get && c == "/api/mixer") { Json(stream, 200, new { sessoes = Mixer.Listar() }); return; }
        if (post && c == "/api/mixer")
        {
            var corpo = CorpoJson(p);
            double? volume = null; bool? mudo = null;
            try { if (corpo["volume"] != null) volume = corpo["volume"]!.GetValue<double>(); } catch { }
            try { if (corpo["mudo"] != null) mudo = corpo["mudo"]!.GetValue<bool>(); } catch { }
            var r = Mixer.Definir(Texto(corpo, "processo"), volume, mudo);
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (get && c == "/api/obs") { Json(stream, 200, Obs.Estado()); return; }
        if (post && c == "/api/obs")
        {
            var r = Obs.Executar(CorpoJson(p));
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (get && c == "/api/eventos") { Json(stream, 200, Estado.Eventos()); return; }
        if (get && c == "/api/mapa/status")
        {
            var pronto = File.Exists(Path.Combine(Ambiente.Pasta, "mapa-tiles", "meta.json"));
            Json(stream, 200, new { estado = pronto ? "pronto" : "sem tiles" });
            return;
        }
        if (get && c == "/api/creditos") { Json(stream, 200, Estado.Creditos()); return; }
        if (post && c == "/api/creditos")
        {
            var r = Estado.SalvarCredito(CorpoJson(p));
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (get && c == "/api/voz/status") { Json(stream, 200, Estado.VozStatus()); return; }
        if (post && c == "/api/voz")
        {
            var r = Estado.IniciarVoz();
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (get && c == "/api/programas")
        { Json(stream, 200, new { programas = Estado.Programas() }); return; }
        if (get && c == "/api/atalhos")
        { Responder(stream, 200, "application/json; charset=utf-8",
            Encoding.UTF8.GetBytes(Estado.Atalhos().ToJsonString())); return; }
        if (post && c == "/api/atalhos")
        {
            var r = Estado.SalvarAtalhos(CorpoJson(p));
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }
        if (post && c == "/api/abrir")
        {
            var r = Estado.AbrirAtalho(Texto(CorpoJson(p), "nome"));
            Json(stream, r.ok ? 200 : 409, new { ok = r.ok, mensagem = r.mensagem });
            return;
        }

        if (!get)
        { Json(stream, 404, new { ok = false, erro = "rota nao encontrada" }); return; }
        if (c == "/" || c == "")
        { Responder(stream, 302, "text/plain; charset=utf-8",
            Array.Empty<byte>(), "Location: /descanso.html\r\n"); return; }

        ServirArquivo(stream, c);
    }

    private void ServirArquivo(NetworkStream stream, string caminho)
    {
        var relativo = caminho.TrimStart('/').Replace('/', '\\');
        var completo = Path.GetFullPath(Path.Combine(Ambiente.Pasta, relativo));
        var nome = Path.GetFileName(completo);
        var extensao = Path.GetExtension(completo);
        bool dentro = completo.StartsWith(Ambiente.Pasta + "\\",
            StringComparison.OrdinalIgnoreCase);
        if (!dentro || ArquivosProibidos.Contains(nome) ||
            !Tipos.TryGetValue(extensao, out var tipo) || !File.Exists(completo))
        {
            Responder(stream, 404, "text/plain; charset=utf-8",
                Encoding.UTF8.GetBytes("Arquivo nao encontrado"));
            return;
        }
        var corpo = File.ReadAllBytes(completo);
        // Injeta o cliente de tempo real na pagina sem alterar o arquivo:
        // a descanso.html continua a mesma da v9.56 no disco.
        if (nome.Equals("descanso.html", StringComparison.OrdinalIgnoreCase))
        {
            var html = Encoding.UTF8.GetString(corpo);
            if (!html.Contains("tempo-real.js"))
                html = html.Replace("</body>",
                    "<script src=\"tempo-real.js\"></script></body>");
            corpo = Encoding.UTF8.GetBytes(html);
        }
        Responder(stream, 200, tipo, corpo);
    }

    // Tempo real (SSE): empurra musica/gaming/ETS a cada 1s e PC a
    // cada 3s, so enquanto o tablet estiver conectado. Substitui o
    // polling tela a tela conforme as telas forem migrando; a pagina
    // atual continua funcionando pelo polling, sem quebra.
    private void TempoReal(NetworkStream stream)
    {
        var cabecalho = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-cache\r\nConnection: close\r\n\r\n";
        var bytes = Encoding.ASCII.GetBytes(cabecalho);
        stream.Write(bytes, 0, bytes.Length);
        stream.Flush();

        int ciclo = 0;
        while (!_parar.IsCancellationRequested)
        {
            try
            {
                EnviarEvento(stream, "musica", Estado.Musica());
                EnviarEvento(stream, "gaming", Estado.Gaming());
                EnviarEvento(stream, "ets", Ets.Telemetria());
                if (ciclo % 3 == 0) EnviarEvento(stream, "pc", Estado.Pc());
                stream.Flush();
            }
            catch { break; } // tablet saiu: encerra sem ruido
            ciclo++;
            Thread.Sleep(1000);
        }
    }

    private static void EnviarEvento(NetworkStream stream, string nome, object dados)
    {
        var texto = "event: " + nome + "\ndata: " +
                    JsonSerializer.Serialize(dados) + "\n\n";
        var bytes = Encoding.UTF8.GetBytes(texto);
        stream.Write(bytes, 0, bytes.Length);
    }

    // Cliente ES5 (WebView antigo do Tab A6): guarda o ultimo estado
    // em window.MONITORZINHO_TEMPO_REAL e avisa via evento. Nenhuma
    // tela depende dele ainda; e a ponte para aposentar o polling.
    private const string TempoRealJs = @"
(function () {
  if (!window.EventSource) return;
  window.MONITORZINHO_TEMPO_REAL = {};
  var fonte = null;
  function ligar() {
    fonte = new EventSource('/api/tempo-real');
    var nomes = ['musica', 'gaming', 'ets', 'pc'];
    for (var i = 0; i < nomes.length; i++) {
      (function (nome) {
        fonte.addEventListener(nome, function (ev) {
          try {
            var dados = JSON.parse(ev.data);
            window.MONITORZINHO_TEMPO_REAL[nome] = dados;
            var evento = document.createEvent('CustomEvent');
            evento.initCustomEvent('monitorzinho:' + nome, false, false, dados);
            document.dispatchEvent(evento);
          } catch (e) {}
        });
      })(nomes[i]);
    }
    fonte.onerror = function () {
      try { fonte.close(); } catch (e) {}
      setTimeout(ligar, 5000);
    };
  }
  ligar();
})();
";
}
