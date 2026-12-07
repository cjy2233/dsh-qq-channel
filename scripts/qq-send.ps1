# qq-send.ps1 —— 通过 NapCat(OneBot v11 HTTP) 给指定 QQ 发一条私聊。
param(
    [Parameter(Mandatory = $true)][string]$Text,
    [long]$To = 2707205622,
    [string]$TokenFile = 'D:\Deepseek\news\qq-bridge\napcat\config\onebot11_1684462808.json',
    [string]$Base = 'http://127.0.0.1:3000'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$config = Get-Content $TokenFile -Raw | ConvertFrom-Json
$token = $config.network.httpServers[0].token

$payload = @{ user_id = $To; message = @(@{ type = 'text'; data = @{ text = $Text } }) } | ConvertTo-Json -Depth 5 -Compress
try {
    $resp = Invoke-RestMethod -Uri "$Base/send_private_msg" -Method Post `
        -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 15
    if ($resp.status -eq 'ok') { "sent ok (message_id=$($resp.data.message_id))" }
    else { "failed: $($resp | ConvertTo-Json -Compress)" }
}
catch {
    "ERROR: $($_.Exception.Message)"
    exit 1
}
