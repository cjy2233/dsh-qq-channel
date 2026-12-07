# notify.ps1 —— 通知通道：QQ 必发；邮件在配置齐全时才发（scripts/mail.config.json）。
# 邮件配置格式：{ "smtp": "smtp.qq.com", "port": 465, "ssl": true, "user": "...", "password": "...", "from": "..." }
param(
    [Parameter(Mandatory = $true)][string]$Text,
    [string]$Mail = '',
    [string]$TokenFile = 'D:\Deepseek\news\qq-bridge\napcat\config\onebot11_1684462808.json',
    [string]$To = '2707205622'
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$results = @{}

try {
    $qq = & (Join-Path $here 'qq-send.ps1') -Text $Text -To $To -TokenFile $TokenFile
    $results.qq = $qq
}
catch {
    $results.qq = 'ERROR: ' + $_.Exception.Message
}

$mailConfigPath = Join-Path $here 'mail.config.json'
if ((Test-Path $mailConfigPath) -and $Mail -ne '') {
    try {
        $mc = Get-Content $mailConfigPath -Raw | ConvertFrom-Json
        $params = @{
            SmtpServer = $mc.smtp
            Port       = [int]$mc.port
            UseSsl     = [bool]$mc.ssl
            From       = $mc.from
            To         = ($Mail -split ',')
            Subject    = 'DSH 通知 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')
            Body       = $Text
            Credential = New-Object System.Management.Automation.PSCredential($mc.user, (ConvertTo-SecureString $mc.password -AsPlainText -Force))
        }
        Send-MailMessage @params
        $results.mail = 'sent to ' + $Mail
    }
    catch {
        $results.mail = 'ERROR: ' + $_.Exception.Message
    }
}
else {
    $results.mail = 'skipped (no scripts/mail.config.json or no recipients)'
}

$results | ConvertTo-Json -Compress
