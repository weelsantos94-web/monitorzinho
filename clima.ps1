# clima.ps1 - tela de clima estilo Echo Show (v9.48, base do Claude adaptada
# ao servidor socket do monitorzinho). Dados: Open-Meteo, sem chave.
# Localizacao: localizacao.txt local (nunca vai pro GitHub) via Local-DoClima;
# sem arquivo, centro de Sao Paulo. Repo publico: sem endereco de casa aqui.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$script:ClimaTelaJson = $null
$script:ClimaTelaProxima = [datetime]::MinValue
$script:ClimaTelaVelho = $false

function Clima-Tela-Json {
    if ((Get-Date) -ge $script:ClimaTelaProxima) {
        try {
            $lat = '-23.55'; $lon = '-46.63'
            if (Get-Command Local-DoClima -ErrorAction SilentlyContinue) {
                $local = Local-DoClima
                if ($local.lat) { $lat = [string]$local.lat }
                if ($local.lon) { $lon = [string]$local.lon }
            }
            $url = "https://api.open-meteo.com/v1/forecast?latitude=$lat&longitude=$lon&timezone=auto" +
              '&current=temperature_2m,is_day,weather_code,wind_speed_10m,uv_index' +
              '&hourly=temperature_2m,weather_code,is_day,precipitation_probability&forecast_hours=7' +
              '&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&forecast_days=7'
            $script:ClimaTelaJson = (Invoke-WebRequest $url -UseBasicParsing -TimeoutSec 5).Content
            $script:ClimaTelaVelho = $false
            $script:ClimaTelaProxima = (Get-Date).AddMinutes(2)
        } catch {
            # Mantem o ultimo dado bom e tenta de novo em 1 min.
            $script:ClimaTelaVelho = $true
            $script:ClimaTelaProxima = (Get-Date).AddMinutes(1)
            try { Registrar-Log ('clima tela: ' + $_.Exception.Message) } catch {}
        }
    }
    return $script:ClimaTelaJson
}
