# Roda sozinho (GitHub Actions a cada 5 min, ou no PC ao ligar).
# Procura posts PUBLICADOS pelo Zernio nos ultimos dias que tenham no metadata
#   dmPalavra (CASA/PLANTA/QUERO) e dmLink (checkout)
# e cria a automacao comentario -> DM em cada rede (Insta e Face) que ainda nao tiver.
# -Teste: so mostra o que faria, nao cria nada.
# -SimularPostId/-SimularPalavra/-SimularLink: testa com um post sem metadata (use com -Teste).
param(
  [switch]$Teste,
  [int]$Dias = 3,
  [string]$SimularPostId,
  [string]$SimularPalavra,
  [string]$SimularLink
)
$ErrorActionPreference = "Stop"
$base = "https://zernio.com/api/v1"
$key = $env:ZERNIO_API_KEY
if (-not $key) { try { $key = [Environment]::GetEnvironmentVariable("ZERNIO_API_KEY", "User") } catch { } }
if (-not $key) { throw "Chave ZERNIO_API_KEY nao encontrada." }
$h = @{ Authorization = "Bearer $key" }

function Invoke-Zernio($method, $path, $body) {
  $p = @{ Method = $method; Uri = "$base$path"; Headers = $h; UseBasicParsing = $true }
  if ($body) {
    $p.Body = [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 10))
    $p.ContentType = "application/json; charset=utf-8"
  }
  try { $r = Invoke-WebRequest @p }
  catch {
    $msg = $_.ErrorDetails.Message
    throw "Erro do Zernio ($method $path): $($_.Exception.Message) $msg"
  }
  [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
}
function Get-Id($v) { if ($v -and $v._id) { $v._id } else { $v } }
function Get-Codigo($url) {
  $u = ($url -split '\?')[0].TrimEnd('/')
  ($u -split '/')[-1]
}

$textos = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot "textos.json") | ConvertFrom-Json
$contas = @((Invoke-Zernio GET "/accounts").accounts | Where-Object { $_.isActive })
$profileId = Get-Id ($contas | Select-Object -First 1).profileId
$autos = @((Invoke-Zernio GET "/comment-automations?profileId=$profileId").automations)
$jaTem = @{}
foreach ($a in $autos) {
  if ($a.platformPostId) { $jaTem[[string]$a.platformPostId] = $true }
  # armada antes de publicar (armar-agendados.ps1): chave = postId do Zernio + conta
  if ($a.postId) { $jaTem["$($a.postId)|$(Get-Id $a.accountId)"] = $true }
}

# Posts a verificar
if ($SimularPostId) {
  $p = (Invoke-Zernio GET "/posts/$SimularPostId").post
  $p | Add-Member -Force -NotePropertyName metadata -NotePropertyValue ([pscustomobject]@{ dmPalavra = $SimularPalavra; dmLink = $SimularLink })
  $posts = @($p)
} else {
  $desde = (Get-Date).ToUniversalTime().AddDays(-$Dias).ToString("yyyy-MM-dd")
  $posts = @((Invoke-Zernio GET "/posts?fromDate=$desde&limit=50").posts)
}
$posts = @($posts | Where-Object { $_.metadata -and $_.metadata.dmPalavra -and $_.metadata.dmLink })
"Posts com automacao pedida: $($posts.Count)"

$criadas = 0; $erros = 0
foreach ($post in $posts) {
  $Palavra = ([string]$post.metadata.dmPalavra).Trim().ToUpper()
  $Link = [string]$post.metadata.dmLink
  $t = $textos.$Palavra
  if (-not $t -or $Palavra -eq "_COMUM") { "ERRO: palavra '$Palavra' sem textos (post $($post._id))"; $erros++; continue }

  foreach ($alvoP in @($post.platforms)) {
    $rede = $alvoP.platform
    if ($rede -notin @("instagram", "facebook")) { continue }
    if ($alvoP.status -ne "published" -or -not $alvoP.platformPostUrl) { "[$rede] post $($post._id) ainda nao publicado ($($alvoP.status))"; continue }
    $accId = Get-Id $alvoP.accountId
    $acc = $contas | Where-Object { $_._id -eq $accId } | Select-Object -First 1
    if (-not $acc) { "ERRO: conta $accId nao encontrada"; $erros++; continue }
    if ($jaTem["$($post._id)|$accId"]) { "[$rede] post $($post._id) ja tem automacao armada"; continue }

    $url = $alvoP.platformPostUrl
    $code = Get-Codigo $url
    # Acha o id que o Zernio usa nas automacoes (o mesmo da lista de posts externos)
    $ext = @((Invoke-Zernio GET "/external-posts?accountId=$($acc._id)&limit=100").posts)
    $alvo = $ext | Where-Object { $_.platformPostUrl -eq $url -or ($alvoP.platformPostId -and $_.platformPostId -eq $alvoP.platformPostId) -or $_.platformPostUrl -match "/$([regex]::Escape($code))(/|$|\?)" } | Select-Object -First 1
    if (-not $alvo) {
      try { $s = Invoke-Zernio POST "/posts/sync-external" @{ accountId = $acc._id; url = $url }; if ($s.found -and $s.post) { $alvo = $s.post } } catch { }
    }
    if (-not $alvo) { "[$rede] $url ainda nao sincronizado, tento na proxima rodada"; continue }
    $ppid = [string]$alvo.platformPostId
    if ($jaTem[$ppid]) { "[$rede] $url ja tem automacao"; continue }

    $legenda = ([string]$alvo.content -replace '\s+', ' ')
    if ($legenda.Length -gt 60) { $legenda = $legenda.Substring(0, 60) + "..." }
    $c = $textos._comum
    $palavras = @($Palavra)
    if ($t.palavras) { $palavras = @($t.palavras) }
    if ($c.interesse) { $palavras = @($palavras + $c.interesse) }
    $palavras = @($palavras | ForEach-Object { $_.ToUpper() } | Select-Object -Unique)
    $excluir = @()
    if ($c.bloquear) { $excluir += $c.bloquear }
    if ($t.excluir) { $excluir += $t.excluir }
    $modo = "contains"
    if ($t.modo) { $modo = $t.modo } elseif ($c.modo) { $modo = $c.modo }

    $body = [ordered]@{
      profileId              = $profileId
      accountId              = $acc._id
      trigger                = "comment"
      platformPostId         = $ppid
      postTitle              = $legenda
      name                   = "$Palavra - $(if ($rede -eq 'facebook') { 'FB ' })$code"
      keywords               = $palavras
      matchMode              = $modo
      dmMessage              = $t.dm
      buttons                = @(@{ type = "url"; title = $t.botao; url = $Link })
      commentReply           = $t.respostas[0]
      commentReplyVariations = @($t.respostas | Select-Object -Skip 1)
      publicReplyPolicy      = "after_dm"
    }
    if ($modo -eq "word") { $body.typoTolerance = $true }
    if ($excluir.Count -gt 0) { $body.excludeKeywords = @($excluir) }

    if ($Teste) { "[$rede] TESTE: criaria '$($body.name)' no post $ppid ($url) -> $Link"; continue }
    try {
      $res = Invoke-Zernio POST "/comment-automations" $body
      if ($res.success) { "[$rede] CRIADA '$($body.name)' -> $Link (id $($res.automation.id))"; $jaTem[$ppid] = $true; $criadas++ }
      else { "[$rede] resposta inesperada: $($res | ConvertTo-Json -Depth 5 -Compress)"; $erros++ }
    } catch {
      if ("$_" -match '409') { "[$rede] $url ja tem automacao (409)"; $jaTem[$ppid] = $true }
      else { "[$rede] ERRO ao criar: $_"; $erros++ }
    }
  }
}
"Criadas: $criadas | Erros: $erros"
if ($erros -gt 0) { exit 1 }
