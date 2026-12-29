using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace MonitorzinhoAgente;

// Descoberta automatica (mDNS/Bonjour) sem dependencia externa:
// responde consultas por _monitorzinho._tcp.local com PTR/SRV/TXT/A,
// para o tablet achar o PC pelo nome do servico em vez de varrer a
// sub-rede atras da porta. O app atual ainda varre a rede; esta e a
// ponte para ele parar de depender de IP.
public sealed class Mdns : IDisposable
{
    private readonly string _nome;
    private readonly int _porta;
    private UdpClient? _udp;
    private readonly CancellationTokenSource _parar = new();
    private const string Servico = "_monitorzinho._tcp.local";

    public Mdns(string nome, int porta)
    {
        _nome = Sanear(nome);
        _porta = porta;
    }

    private static string Sanear(string nome)
    {
        var limpo = new string(nome.Where(c =>
            char.IsLetterOrDigit(c) || c == '-').ToArray());
        return limpo.Length == 0 ? "monitorzinho" : limpo;
    }

    public void Iniciar()
    {
        _udp = new UdpClient();
        _udp.Client.SetSocketOption(SocketOptionLevel.Socket,
            SocketOptionName.ReuseAddress, true);
        _udp.Client.Bind(new IPEndPoint(IPAddress.Any, 5353));
        _udp.JoinMulticastGroup(IPAddress.Parse("224.0.0.251"));
        _ = Task.Run(Escutar);
        Anunciar();
        Ambiente.Log("mDNS ativo (" + Servico + ", instancia " + _nome + ")");
    }

    public void Dispose()
    {
        _parar.Cancel();
        try { _udp?.Close(); } catch { }
    }

    private async Task Escutar()
    {
        while (!_parar.IsCancellationRequested)
        {
            UdpReceiveResult recebido;
            try { recebido = await _udp!.ReceiveAsync(_parar.Token); }
            catch { break; }
            try
            {
                if (EhConsultaParaNos(recebido.Buffer))
                    Responder(recebido.RemoteEndPoint);
            }
            catch { }
        }
    }

    // Le as perguntas do pacote DNS e ve se alguma e pelo nosso
    // servico ou pela instancia/host.
    private bool EhConsultaParaNos(byte[] pacote)
    {
        if (pacote.Length < 12) return false;
        int perguntas = (pacote[4] << 8) | pacote[5];
        int pos = 12;
        for (int i = 0; i < perguntas && pos < pacote.Length; i++)
        {
            var nome = LerNome(pacote, ref pos);
            pos += 4; // tipo + classe
            if (nome.Equals(Servico, StringComparison.OrdinalIgnoreCase) ||
                nome.Equals(_nome + "." + Servico, StringComparison.OrdinalIgnoreCase) ||
                nome.Equals(_nome + ".local", StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    private static string LerNome(byte[] pacote, ref int pos)
    {
        var partes = new List<string>();
        int saltos = 0;
        int atual = pos;
        while (atual < pacote.Length && saltos < 10)
        {
            int tamanho = pacote[atual];
            if (tamanho == 0) { atual++; break; }
            if ((tamanho & 0xC0) == 0xC0)
            {
                if (atual + 1 >= pacote.Length) break;
                atual = ((tamanho & 0x3F) << 8) | pacote[atual + 1];
                saltos++;
                continue;
            }
            if (atual + 1 + tamanho > pacote.Length) break;
            partes.Add(Encoding.ASCII.GetString(pacote, atual + 1, tamanho));
            atual += 1 + tamanho;
        }
        pos = atual;
        return string.Join(".", partes);
    }

    private static List<IPAddress> IpsLocais()
    {
        var ips = new List<IPAddress>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            foreach (var endereco in nic.GetIPProperties().UnicastAddresses)
            {
                var ip = endereco.Address;
                if (ip.AddressFamily != AddressFamily.InterNetwork) continue;
                var texto = ip.ToString();
                if (texto.StartsWith("169.254.")) continue;
                if (!ips.Contains(ip)) ips.Add(ip);
            }
        }
        return ips;
    }

    private void Anunciar() =>
        Responder(new IPEndPoint(IPAddress.Parse("224.0.0.251"), 5353));

    private void Responder(IPEndPoint destino)
    {
        try
        {
            var pacote = MontarResposta();
            _udp?.Send(pacote, pacote.Length, destino);
        }
        catch { }
    }

    private byte[] MontarResposta()
    {
        var ips = IpsLocais();
        using var ms = new MemoryStream();
        void U16(int v) { ms.WriteByte((byte)(v >> 8)); ms.WriteByte((byte)v); }
        void Nome(string nome)
        {
            foreach (var parte in nome.Split('.'))
            {
                var bytes = Encoding.ASCII.GetBytes(parte);
                ms.WriteByte((byte)bytes.Length);
                ms.Write(bytes, 0, bytes.Length);
            }
            ms.WriteByte(0);
        }
        void Registro(string nome, int tipo, byte[] dados)
        {
            Nome(nome); U16(tipo); U16(1); // classe IN
            ms.Write(new byte[] { 0, 0, 0, 120 }, 0, 4); // TTL 120s
            U16(dados.Length);
            ms.Write(dados, 0, dados.Length);
        }
        byte[] NomeBytes(string nome)
        {
            using var m = new MemoryStream();
            foreach (var parte in nome.Split('.'))
            {
                var bytes = Encoding.ASCII.GetBytes(parte);
                m.WriteByte((byte)bytes.Length);
                m.Write(bytes, 0, bytes.Length);
            }
            m.WriteByte(0);
            return m.ToArray();
        }

        var instancia = _nome + "." + Servico;
        var host = _nome + ".local";
        int respostas = 2 + ips.Count; // PTR + SRV + A(s); TXT vai junto
        // Cabecalho: resposta autoritativa, sem perguntas.
        U16(0); U16(0x8400); U16(0); U16(respostas + 1); U16(0); U16(0);

        Registro(Servico, 12, NomeBytes(instancia)); // PTR
        using (var srv = new MemoryStream())
        {
            void S16(int v) { srv.WriteByte((byte)(v >> 8)); srv.WriteByte((byte)v); }
            S16(0); S16(0); S16(_porta); // prioridade, peso, porta
            var alvo = NomeBytes(host);
            srv.Write(alvo, 0, alvo.Length);
            Registro(instancia, 33, srv.ToArray()); // SRV
        }
        var txt = Encoding.ASCII.GetBytes("versao=" + Ambiente.Versao +
                                          " caminho=/descanso.html");
        var txtDados = new byte[txt.Length + 1];
        txtDados[0] = (byte)txt.Length;
        txt.CopyTo(txtDados, 1);
        Registro(instancia, 16, txtDados); // TXT
        foreach (var ip in ips)
            Registro(host, 1, ip.GetAddressBytes()); // A
        return ms.ToArray();
    }
}
