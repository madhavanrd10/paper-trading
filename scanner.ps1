param(
  [switch]$DryRun
)

$ErrorActionPreference = "Continue"
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$baseDir   = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$cfgPath   = Join-Path $baseDir "config.json"
$watchPath = Join-Path $baseDir "watchlist.csv"
$ledgerPath= Join-Path $baseDir "ledger.csv"
$journalPath = Join-Path $baseDir "journal.md"
$scansDir  = Join-Path $baseDir "scans"

New-Item -ItemType Directory -Force -Path $scansDir | Out-Null

$cfg = Get-Content -Raw -Path $cfgPath | ConvertFrom-Json
$watchlist = Import-Csv -Path $watchPath

$istTz = try {
  [System.TimeZoneInfo]::FindSystemTimeZoneById("Asia/Kolkata")
} catch {
  [System.TimeZoneInfo]::FindSystemTimeZoneById("India Standard Time")
}
$nowIst = [System.TimeZoneInfo]::ConvertTimeFromUtc((Get-Date).ToUniversalTime(), $istTz)
$runDate = $nowIst.ToString("yyyy-MM-dd")
$runTimestamp = $nowIst.ToString("yyyy-MM-dd HH:mm IST")

function Get-YahooCandles {
  param([string]$YahooSymbol)
  $encoded = [System.Uri]::EscapeDataString($YahooSymbol)
  $url = "https://query1.finance.yahoo.com/v8/finance/chart/${encoded}?range=2y&interval=1d"
  try {
    $headers = @{ "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" }
    $json = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 12 -ErrorAction Stop
  } catch {
    return $null
  }
  if (-not $json.chart.result -or $json.chart.result.Count -eq 0) { return $null }
  $res = $json.chart.result[0]
  $tsList = $res.timestamp
  if (-not $tsList -or $tsList.Count -lt 210) { return $null }
  $q = $res.indicators.quote[0]
  $byDate = [ordered]@{}
  for ($i = 0; $i -lt $tsList.Count; $i++) {
    $o = $q.open[$i]; $h = $q.high[$i]; $l = $q.low[$i]; $c = $q.close[$i]; $v = $q.volume[$i]
    if ($null -eq $o -or $null -eq $h -or $null -eq $l -or $null -eq $c -or $null -eq $v) { continue }
    $dtUtc = [DateTimeOffset]::FromUnixTimeSeconds([long]$tsList[$i]).UtcDateTime
    $dtIst = [System.TimeZoneInfo]::ConvertTimeFromUtc($dtUtc, $istTz)
    $dKey = $dtIst.ToString("yyyy-MM-dd")
    $byDate[$dKey] = [PSCustomObject]@{
      Date   = $dKey
      Open   = [double]$o
      High   = [double]$h
      Low    = [double]$l
      Close  = [double]$c
      Volume = [double]$v
    }
  }
  $candles = @($byDate.Values)
  if ($candles.Count -lt 210) { return $null }
  return $candles
}

function Get-EmaSeries {
  param([double[]]$Values, [int]$Period)
  $n = $Values.Count
  $ema = New-Object double[] $n
  if ($n -lt $Period) { return $ema }
  $sum = 0.0
  for ($i = 0; $i -lt $Period; $i++) { $sum += $Values[$i] }
  $ema[$Period - 1] = $sum / $Period
  $k = 2.0 / ($Period + 1.0)
  for ($i = $Period; $i -lt $n; $i++) {
    $ema[$i] = ($Values[$i] * $k) + ($ema[$i - 1] * (1.0 - $k))
  }
  return $ema
}

function Get-RsiSeries {
  param([double[]]$Values, [int]$Period = 14)
  $n = $Values.Count
  $rsi = New-Object double[] $n
  if ($n -le $Period) { return $rsi }
  $gainSum = 0.0; $lossSum = 0.0
  for ($i = 1; $i -le $Period; $i++) {
    $diff = $Values[$i] - $Values[$i - 1]
    if ($diff -gt 0) { $gainSum += $diff } else { $lossSum += (-$diff) }
  }
  $avgGain = $gainSum / $Period
  $avgLoss = $lossSum / $Period
  if ($avgLoss -eq 0) { $rsi[$Period] = 100.0 }
  else { $rs = $avgGain / $avgLoss; $rsi[$Period] = 100.0 - (100.0 / (1.0 + $rs)) }
  for ($i = $Period + 1; $i -lt $n; $i++) {
    $diff = $Values[$i] - $Values[$i - 1]
    $g = if ($diff -gt 0) { $diff } else { 0.0 }
    $l = if ($diff -lt 0) { -$diff } else { 0.0 }
    $avgGain = (($avgGain * ($Period - 1)) + $g) / $Period
    $avgLoss = (($avgLoss * ($Period - 1)) + $l) / $Period
    if ($avgLoss -eq 0) { $rsi[$i] = 100.0 }
    else { $rs = $avgGain / $avgLoss; $rsi[$i] = 100.0 - (100.0 / (1.0 + $rs)) }
  }
  return $rsi
}

function Get-GrowwCostBreakdown {
  param([double]$EntryPrice, [double]$ExitPrice, [int]$Qty)
  $buyVal  = $EntryPrice * $Qty
  $sellVal = $ExitPrice * $Qty
  $buyBrok  = [math]::Min([double]$cfg.max_brokerage_inr, [math]::Max([double]$cfg.min_brokerage_inr, [math]::Round($buyVal * [double]$cfg.brokerage_rate, 2)))
  $sellBrok = [math]::Min([double]$cfg.max_brokerage_inr, [math]::Max([double]$cfg.min_brokerage_inr, [math]::Round($sellVal * [double]$cfg.brokerage_rate, 2)))
  $stt      = [math]::Round($buyVal * [double]$cfg.stt_rate, 2) + [math]::Round($sellVal * [double]$cfg.stt_rate, 2)
  $stamp    = [math]::Round($buyVal * [double]$cfg.stamp_duty_buy_rate, 2)
  $exch     = [math]::Round(($buyVal + $sellVal) * [double]$cfg.exchange_txn_rate, 2)
  $sebi     = [math]::Round(($buyVal + $sellVal) * [double]$cfg.sebi_rate, 2)
  $gst      = [math]::Round(($buyBrok + $sellBrok + $exch + $sebi) * [double]$cfg.gst_rate, 2)
  $dp       = [double]$cfg.dp_charge_inr
  $transferExp = $buyBrok + $sellBrok + $stamp + $exch + $sebi + $gst + $dp
  $totalCharges = [math]::Round($transferExp + $stt, 2)
  $gross = [math]::Round($sellVal - $buyVal, 2)
  $taxableGain = $gross - $transferExp
  $taxEst = if ($taxableGain -gt 0) { [math]::Round($taxableGain * [double]$cfg.stcg_tax_rate, 2) } else { 0.0 }
  $net = [math]::Round($gross - $totalCharges - $taxEst, 2)
  return [PSCustomObject]@{
    GrossPnL     = $gross
    TotalCharges = $totalCharges
    STCG_TaxEst  = $taxEst
    NetPnL       = $net
  }
}

# 1. Check Nifty 50 Index regime
Write-Output "Fetching Nifty 50 (^NSEI)..."
$niftyCandles = Get-YahooCandles -YahooSymbol "^NSEI"
$niftyInfo = $null
$niftyAbove200 = $false
$niftyAbove50 = $false
if ($niftyCandles) {
  $nc = [double[]]@($niftyCandles | ForEach-Object { $_.Close })
  $nEma50 = Get-EmaSeries -Values $nc -Period 50
  $nEma200 = Get-EmaSeries -Values $nc -Period 200
  $nRsi = Get-RsiSeries -Values $nc -Period 14
  $li = $nc.Count - 1
  $niftyAbove50 = $nc[$li] -gt $nEma50[$li]
  $niftyAbove200 = $nc[$li] -gt $nEma200[$li]
  $regime = if ($niftyAbove50 -and $niftyAbove200) { "UPTREND (Above 50 & 200 EMA)" }
            elseif ($niftyAbove200) { "PULLBACK / MIXED (Above 200 EMA, Below 50 EMA)" }
            else { "DOWNTREND / CAUTION (Below 200 EMA)" }
  $niftyInfo = [PSCustomObject]@{
    Date   = $niftyCandles[$li].Date
    Close  = [math]::Round($nc[$li], 2)
    EMA50  = [math]::Round($nEma50[$li], 2)
    EMA200 = [math]::Round($nEma200[$li], 2)
    RSI14  = [math]::Round($nRsi[$li], 2)
    Regime = $regime
  }
  Write-Output "Nifty 50 ($($niftyInfo.Date)): $($niftyInfo.Close) | EMA50: $($niftyInfo.EMA50) | EMA200: $($niftyInfo.EMA200) | RSI: $($niftyInfo.RSI14) -> $regime"
} else {
  Write-Output "WARNING: Could not fetch ^NSEI data."
}

# 2. Load ledger
$ledger = @()
if (Test-Path $ledgerPath) {
  $ledger = @(Import-Csv -Path $ledgerPath)
}

# 3. Scan watchlist and cache candles for any open trades
$results = New-Object System.Collections.Generic.List[object]
$failed = New-Object System.Collections.Generic.List[string]
$candleCache = @{}

$count = 0
$total = $watchlist.Count
foreach ($item in $watchlist) {
  $count++
  $sym = $item.Symbol.Trim()
  $ySym = "${sym}.NS"
  $candles = Get-YahooCandles -YahooSymbol $ySym
  if (-not $candles) {
    $failed.Add($sym)
    continue
  }
  $candleCache[$sym] = $candles

  $closes = [double[]]@($candles | ForEach-Object { $_.Close })
  $ema50Arr  = Get-EmaSeries -Values $closes -Period 50
  $ema200Arr = Get-EmaSeries -Values $closes -Period 200
  $rsiArr    = Get-RsiSeries -Values $closes -Period 14
  $lastIdx   = $candles.Count - 1
  $bar       = $candles[$lastIdx]
  $prevBar   = $candles[$lastIdx - 1]
  $ema50     = $ema50Arr[$lastIdx]
  $ema200    = $ema200Arr[$lastIdx]
  $rsi       = $rsiArr[$lastIdx]
  $prevRsi   = $rsiArr[$lastIdx - 1]

  # Volume analysis (last N sessions)
  $volLookback = [int]$cfg.volume_lookback_days
  $vStart = [math]::Max(1, $candles.Count - $volLookback)
  $greenVols = New-Object System.Collections.Generic.List[double]
  $redVols   = New-Object System.Collections.Generic.List[double]
  for ($j = $vStart; $j -le $lastIdx; $j++) {
    $b = $candles[$j]
    $pb = $candles[$j - 1]
    if ($b.Close -gt $b.Open -or ($b.Close -eq $b.Open -and $b.Close -ge $pb.Close)) {
      $greenVols.Add($b.Volume)
    } else {
      $redVols.Add($b.Volume)
    }
  }
  $greenAvg = if ($greenVols.Count -gt 0) { ($greenVols | Measure-Object -Average).Average } else { 0.0 }
  $redAvg   = if ($redVols.Count -gt 0)   { ($redVols   | Measure-Object -Average).Average } else { 0.0 }
  $volRatio = if ($redAvg -gt 0) { [math]::Round($greenAvg / $redAvg, 2) } else { 0.0 }

  # Swing low & SL/Target
  $swLookback = [int]$cfg.swing_low_lookback_days
  $swStart = [math]::Max(0, $candles.Count - $swLookback)
  $swingLow = [double]::MaxValue
  for ($j = $swStart; $j -le $lastIdx; $j++) {
    if ($candles[$j].Low -lt $swingLow) { $swingLow = $candles[$j].Low }
  }
  $sl = [math]::Round($swingLow * (1.0 - ([double]$cfg.stop_loss_buffer_pct / 100.0)), 2)
  $riskPerShare = $bar.Close - $sl
  $riskPct = if ($bar.Close -gt 0) { [math]::Round(($riskPerShare / $bar.Close) * 100.0, 2) } else { 99.0 }
  $rr = [double]$cfg.min_reward_risk_ratio
  $target = [math]::Round($bar.Close + ($riskPerShare * $rr), 2)
  $targetPct = if ($bar.Close -gt 0) { [math]::Round((($target - $bar.Close) / $bar.Close) * 100.0, 2) } else { 0.0 }

  # 4-point filter checks
  $passTrend  = ($bar.Close -gt $ema50) -and ($bar.Close -gt $ema200) -and ($ema50 -gt $ema200)
  $passSL     = ($riskPct -ge [double]$cfg.stop_loss_min_pct) -and ($riskPct -le [double]$cfg.stop_loss_max_pct)
  $passVol    = ($greenVols.Count -ge 3) -and ($redVols.Count -ge 2) -and ($volRatio -gt 1.0)
  $passRsi    = ($rsi -ge [double]$cfg.rsi_min) -and ($rsi -le [double]$cfg.rsi_max) -and ($rsi -ge $prevRsi) -and ($bar.Close -gt $bar.Open)
  $affordable = ($bar.Close -le [double]$cfg.capital_per_trade_inr)
  $qty        = [int][math]::Floor([double]$cfg.capital_per_trade_inr / $bar.Close)

  $filtersPassed = ([int]$passTrend) + ([int]$passSL) + ([int]$passVol) + ([int]$passRsi)
  # Score prioritizes vol strength, RSI centered ~49, and clean ~5% risk
  $score = 0.0
  if ($filtersPassed -eq 4 -and $affordable) {
    $score = 100.0 + ([math]::Min($volRatio, 2.5) * 10.0) - [math]::Abs($rsi - 49.0) - ([math]::Abs($riskPct - 5.0) * 1.5)
  } else {
    $score = ($filtersPassed * 20.0) + ([math]::Min($volRatio, 2.0) * 2.0)
  }

  $results.Add([PSCustomObject]@{
    Symbol        = $sym
    Company       = $item.Company
    Index         = $item.Index
    BarDate       = $bar.Date
    Close         = [math]::Round($bar.Close, 2)
    EMA50         = [math]::Round($ema50, 2)
    EMA200        = [math]::Round($ema200, 2)
    RSI14         = [math]::Round($rsi, 2)
    PrevRSI14     = [math]::Round($prevRsi, 2)
    VolRatio      = $volRatio
    SwingLow      = [math]::Round($swingLow, 2)
    StopLoss      = $sl
    Target        = $target
    RiskPct       = $riskPct
    TargetPct     = $targetPct
    Qty           = $qty
    Affordable    = $affordable
    PassTrend     = $passTrend
    PassSL        = $passSL
    PassVol       = $passVol
    PassRsi       = $passRsi
    FiltersPassed = $filtersPassed
    Score         = [math]::Round($score, 2)
  })
}

Write-Output "Scanned $($results.Count)/$total tickers (failed: $($failed.Count))"
if ($failed.Count -gt 0) {
  Write-Output "Failed tickers: $($failed -join ', ')"
}

# Save daily scan CSV
$scanCsvPath = Join-Path $scansDir "scan-${runDate}.csv"
$results | Sort-Object -Property Score -Descending | Export-Csv -Path $scanCsvPath -NoTypeInformation -Encoding UTF8

# 4. Update any OPEN paper trades (check SL / Target / Time Exit)
$closedEvents = New-Object System.Collections.Generic.List[string]
$openedEvents = New-Object System.Collections.Generic.List[string]

foreach ($trade in $ledger) {
  if ($trade.Status -ne "OPEN") { continue }
  $tSym = $trade.Symbol
  $cList = $candleCache[$tSym]
  if (-not $cList) { continue }
  $entryDate = $trade.EntryDate
  $slPrice   = [double]$trade.StopLoss
  $tgtPrice  = [double]$trade.Target
  $entryPx   = [double]$trade.EntryPrice
  $qty       = [int]$trade.Qty

  $futureBars = @($cList | Where-Object { $_.Date -gt $entryDate })
  $hitExit = $false
  foreach ($fb in $futureBars) {
    $days = ([datetime]$fb.Date - [datetime]$entryDate).Days
    if ($fb.Open -le $slPrice) {
      # Gap down past stop-loss fills at open
      $cost = Get-GrowwCostBreakdown -EntryPrice $entryPx -ExitPrice $fb.Open -Qty $qty
      $trade.Status = "CLOSED"; $trade.ExitDate = $fb.Date; $trade.ExitPrice = [math]::Round($fb.Open, 2)
      $trade.ExitReason = "STOP_LOSS_GAP"; $trade.GrossPnL = $cost.GrossPnL; $trade.ChargesINR = $cost.TotalCharges
      $trade.STCG_TaxEst = $cost.STCG_TaxEst; $trade.NetPnL = $cost.NetPnL; $trade.DaysHeld = $days
      $hitExit = $true; break
    }
    elseif ($fb.Low -le $slPrice) {
      $cost = Get-GrowwCostBreakdown -EntryPrice $entryPx -ExitPrice $slPrice -Qty $qty
      $trade.Status = "CLOSED"; $trade.ExitDate = $fb.Date; $trade.ExitPrice = [math]::Round($slPrice, 2)
      $trade.ExitReason = "STOP_LOSS"; $trade.GrossPnL = $cost.GrossPnL; $trade.ChargesINR = $cost.TotalCharges
      $trade.STCG_TaxEst = $cost.STCG_TaxEst; $trade.NetPnL = $cost.NetPnL; $trade.DaysHeld = $days
      $hitExit = $true; break
    }
    elseif ($fb.Open -ge $tgtPrice) {
      $cost = Get-GrowwCostBreakdown -EntryPrice $entryPx -ExitPrice $fb.Open -Qty $qty
      $trade.Status = "CLOSED"; $trade.ExitDate = $fb.Date; $trade.ExitPrice = [math]::Round($fb.Open, 2)
      $trade.ExitReason = "TARGET_GAP"; $trade.GrossPnL = $cost.GrossPnL; $trade.ChargesINR = $cost.TotalCharges
      $trade.STCG_TaxEst = $cost.STCG_TaxEst; $trade.NetPnL = $cost.NetPnL; $trade.DaysHeld = $days
      $hitExit = $true; break
    }
    elseif ($fb.High -ge $tgtPrice) {
      $cost = Get-GrowwCostBreakdown -EntryPrice $entryPx -ExitPrice $tgtPrice -Qty $qty
      $trade.Status = "CLOSED"; $trade.ExitDate = $fb.Date; $trade.ExitPrice = [math]::Round($tgtPrice, 2)
      $trade.ExitReason = "TARGET_HIT"; $trade.GrossPnL = $cost.GrossPnL; $trade.ChargesINR = $cost.TotalCharges
      $trade.STCG_TaxEst = $cost.STCG_TaxEst; $trade.NetPnL = $cost.NetPnL; $trade.DaysHeld = $days
      $hitExit = $true; break
    }
    elseif ($days -ge [int]$cfg.max_holding_days) {
      $cost = Get-GrowwCostBreakdown -EntryPrice $entryPx -ExitPrice $fb.Close -Qty $qty
      $trade.Status = "CLOSED"; $trade.ExitDate = $fb.Date; $trade.ExitPrice = [math]::Round($fb.Close, 2)
      $trade.ExitReason = "TIME_EXIT_90D"; $trade.GrossPnL = $cost.GrossPnL; $trade.ChargesINR = $cost.TotalCharges
      $trade.STCG_TaxEst = $cost.STCG_TaxEst; $trade.NetPnL = $cost.NetPnL; $trade.DaysHeld = $days
      $hitExit = $true; break
    }
  }
  if ($hitExit) {
    $closedEvents.Add("CLOSED $($trade.TradeId) $tSym on $($trade.ExitDate) at Rs $($trade.ExitPrice) ($($trade.ExitReason)) | Net PnL: Rs $($trade.NetPnL)")
  }
}

# 5. Open a new paper trade if slot available and filters pass
$openTrades = @($ledger | Where-Object { $_.Status -eq "OPEN" })
$qualified = @($results | Where-Object { $_.FiltersPassed -eq 4 -and $_.Affordable } | Sort-Object -Property Score -Descending)
$nearMisses = @($results | Where-Object { $_.FiltersPassed -eq 3 -and $_.Affordable -and $_.PassTrend } | Sort-Object -Property VolRatio -Descending | Select-Object -First 8)
$allQualifiedUnfiltered = @($results | Where-Object { $_.FiltersPassed -eq 4 } | Sort-Object -Property Score -Descending)

$canOpenByRegime = if ($cfg.require_nifty_above_ema200) { $niftyAbove200 } else { $true }
$skipReason = ""
if (-not $DryRun -and $cfg.auto_open_paper_trade -and $openTrades.Count -lt [int]$cfg.max_open_positions) {
  if (-not $canOpenByRegime) {
    $skipReason = "CASH / WAIT: Nifty 50 is below its 200 EMA (broad downtrend filter active)."
  } elseif ($qualified.Count -eq 0) {
    $skipReason = "NO SETUP: Zero affordable stocks (<= Rs 5,000) passed all 4 technical filters today."
  } else {
    $pick = $qualified[0]
    $nextId = "PT-{0:D3}" -f ($ledger.Count + 1)
    $invested = [math]::Round($pick.Close * $pick.Qty, 2)
    $newTrade = [PSCustomObject]@{
      TradeId     = $nextId
      Symbol      = $pick.Symbol
      Index       = $pick.Index
      EntryDate   = $pick.BarDate
      EntryPrice  = $pick.Close
      Qty         = $pick.Qty
      InvestedINR = $invested
      StopLoss    = $pick.StopLoss
      Target      = $pick.Target
      RiskPct     = $pick.RiskPct
      TargetPct   = $pick.TargetPct
      Status      = "OPEN"
      ExitDate    = ""
      ExitPrice   = ""
      ExitReason  = ""
      GrossPnL    = ""
      ChargesINR  = ""
      STCG_TaxEst = ""
      NetPnL      = ""
      DaysHeld    = "0"
      EntryNotes  = "EMA50=$($pick.EMA50); EMA200=$($pick.EMA200); RSI=$($pick.RSI14) (prev $($pick.PrevRSI14)); VolRatio=$($pick.VolRatio); SwLow=$($pick.SwingLow)"
    }
    $ledger = @($ledger) + @($newTrade)
    $openedEvents.Add("OPENED $nextId $($pick.Symbol) ($($pick.Index)) on $($pick.BarDate) | $($pick.Qty) sh @ Rs $($pick.Close) = Rs $invested | SL: Rs $($pick.StopLoss) (-$($pick.RiskPct)%) | Target: Rs $($pick.Target) (+$($pick.TargetPct)%)")
  }
}

# Persist ledger cleanly (even if empty, keep headers)
if (-not $DryRun) {
  if ($ledger.Count -gt 0) {
    $ledger | Export-Csv -Path $ledgerPath -NoTypeInformation -Encoding UTF8
  }
}

# 6. Build journal.md summary
$openTrades = @($ledger | Where-Object { $_.Status -eq "OPEN" })
$closedTrades = @($ledger | Where-Object { $_.Status -eq "CLOSED" })
$wins = @($closedTrades | Where-Object { [double]$_.NetPnL -gt 0 })
$losses = @($closedTrades | Where-Object { [double]$_.NetPnL -le 0 })
$cumNet = 0.0; $cumGross = 0.0; $cumFees = 0.0; $cumTax = 0.0
foreach ($ct in $closedTrades) {
  $cumNet += [double]$ct.NetPnL
  $cumGross += [double]$ct.GrossPnL
  $cumFees += [double]$ct.ChargesINR
  $cumTax += [double]$ct.STCG_TaxEst
}
$winRate = if ($closedTrades.Count -gt 0) { [math]::Round(($wins.Count / $closedTrades.Count) * 100.0, 1) } else { 0.0 }

$md = New-Object System.Collections.Generic.List[string]
$md.Add("# Paper Swing Trading Journal")
$md.Add("")
$md.Add("**Last Updated:** $runTimestamp  ")
$md.Add("**Universe:** Official Nifty 50 + Nifty Midcap 50 ($($results.Count)/$total scanned)  ")
$md.Add("**Rules:** Rs 5,000/trade | Max 1 open position | 1D chart: >50 & >200 EMA, Swing-Low SL (2.5–7.5%), 2:1 Target, Green>Red Vol (15d), RSI 40–58 turning up")
$md.Add("")
$md.Add("## 1. Market Regime (Nifty 50 Index)")
if ($niftyInfo) {
  $md.Add("- **Date:** $($niftyInfo.Date) | **Close:** $($niftyInfo.Close) | **EMA 50:** $($niftyInfo.EMA50) | **EMA 200:** $($niftyInfo.EMA200) | **RSI(14):** $($niftyInfo.RSI14)")
  $md.Add("- **Status:** **$($niftyInfo.Regime)**")
} else {
  $md.Add("- Nifty 50 data unavailable on this run.")
}
$md.Add("")

if ($closedEvents.Count -gt 0 -or $openedEvents.Count -gt 0) {
  $md.Add("## 2. Actions Taken Today")
  foreach ($ev in $closedEvents) { $md.Add("- $ev") }
  foreach ($ev in $openedEvents) { $md.Add("- $ev") }
  $md.Add("")
}

$md.Add("## Open Paper Position")
if ($openTrades.Count -eq 0) {
  $note = if ($skipReason) { $skipReason } else { "No open position." }
  $md.Add("- **CASH** — $note")
} else {
  foreach ($ot in $openTrades) {
    $curRow = $results | Where-Object { $_.Symbol -eq $ot.Symbol } | Select-Object -First 1
    $curPx = if ($curRow) { $curRow.Close } else { [double]$ot.EntryPrice }
    $curDt = if ($curRow) { $curRow.BarDate } else { $ot.EntryDate }
    $days = ([datetime]$curDt - [datetime]$ot.EntryDate).Days
    $est = Get-GrowwCostBreakdown -EntryPrice ([double]$ot.EntryPrice) -ExitPrice $curPx -Qty ([int]$ot.Qty)
    $distSL = [math]::Round((($curPx - [double]$ot.StopLoss) / $curPx) * 100.0, 2)
    $distTgt = [math]::Round((([double]$ot.Target - $curPx) / $curPx) * 100.0, 2)
    $md.Add("| Trade | Symbol | Entry | Latest ($curDt) | Qty | Invested | SL | Target | Unrlzd Gross | Est Net (after fees/tax) | Days |")
    $md.Add("|---|---|---|---|---|---|---|---|---|---|---|")
    $md.Add("| $($ot.TradeId) | **$($ot.Symbol)** | Rs $($ot.EntryPrice) ($($ot.EntryDate)) | Rs $curPx | $($ot.Qty) | Rs $($ot.InvestedINR) | Rs $($ot.StopLoss) (-$distSL%) | Rs $($ot.Target) (+$distTgt%) | Rs $($est.GrossPnL) | Rs $($est.NetPnL) | $days |")
    $md.Add("")
    $md.Add("*Entry Notes:* $($ot.EntryNotes)")
  }
}
$md.Add("")

$md.Add("## Closed Trades Scorecard")
$md.Add("- **Total Closed:** $($closedTrades.Count) | **Wins:** $($wins.Count) | **Losses:** $($losses.Count) | **Win Rate:** ${winRate}%")
$md.Add("- **Cumulative Gross P&L:** Rs $([math]::Round($cumGross, 2)) | **Groww/Govt Charges:** Rs $([math]::Round($cumFees, 2)) | **Est STCG Tax (20.8%):** Rs $([math]::Round($cumTax, 2)) | **Cumulative Net P&L:** **Rs $([math]::Round($cumNet, 2))**")
if ($closedTrades.Count -gt 0) {
  $md.Add("")
  $md.Add("| Trade | Symbol | Entry | Exit | Reason | Gross | Fees | Tax Est | Net | Days |")
  $md.Add("|---|---|---|---|---|---|---|---|---|---|")
  foreach ($ct in ($closedTrades | Select-Object -Last 15)) {
    $md.Add("| $($ct.TradeId) | $($ct.Symbol) | Rs $($ct.EntryPrice) ($($ct.EntryDate)) | Rs $($ct.ExitPrice) ($($ct.ExitDate)) | $($ct.ExitReason) | Rs $($ct.GrossPnL) | Rs $($ct.ChargesINR) | Rs $($ct.STCG_TaxEst) | Rs $($ct.NetPnL) | $($ct.DaysHeld) |")
  }
}
$md.Add("")

$md.Add("## 4/4 Filter Matches Today (Affordable <= Rs 5,000)")
if ($qualified.Count -eq 0) {
  $md.Add("- None today.")
  $tooPricey = @($allQualifiedUnfiltered | Where-Object { -not $_.Affordable })
  if ($tooPricey.Count -gt 0) {
    $md.Add("- *Note:* $($tooPricey.Count) stock(s) passed 4/4 filters but cost > Rs 5,000 per share: $(($tooPricey | ForEach-Object { "$($_.Symbol) (Rs $($_.Close))" }) -join ', ')")
  }
} else {
  $md.Add("| Symbol | Index | Close | EMA50 | EMA200 | RSI (prev) | Vol Ratio | SL (Risk%) | Target (Reward%) | Qty |")
  $md.Add("|---|---|---|---|---|---|---|---|---|---|")
  foreach ($qRow in ($qualified | Select-Object -First 10)) {
    $md.Add("| $($qRow.Symbol) | $($qRow.Index) | Rs $($qRow.Close) | $($qRow.EMA50) | $($qRow.EMA200) | $($qRow.RSI14) ($($qRow.PrevRSI14)) | $($qRow.VolRatio)x | Rs $($qRow.StopLoss) (-$($qRow.RiskPct)%) | Rs $($qRow.Target) (+$($qRow.TargetPct)%) | $($qRow.Qty) |")
  }
}
$md.Add("")

$md.Add("## Near-Misses (3/4 Filters, In Uptrend, <= Rs 5,000)")
if ($nearMisses.Count -eq 0) {
  $md.Add("- None today.")
} else {
  $md.Add("| Symbol | Index | Close | RSI (prev) | Vol Ratio | SL Risk% | Missing Filter |")
  $md.Add("|---|---|---|---|---|---|---|")
  foreach ($nm in $nearMisses) {
    $missing = @()
    if (-not $nm.PassSL)  { $missing += "SL($($nm.RiskPct)%)" }
    if (-not $nm.PassVol) { $missing += "Vol($($nm.VolRatio)x)" }
    if (-not $nm.PassRsi) {
      $rTag = if ($nm.RSI14 -ge [double]$cfg.rsi_min -and $nm.RSI14 -le [double]$cfg.rsi_max -and $nm.RSI14 -ge $nm.PrevRSI14) { "Red candle" } else { "RSI($($nm.RSI14), prev $($nm.PrevRSI14))" }
      $missing += $rTag
    }
    $md.Add("| $($nm.Symbol) | $($nm.Index) | Rs $($nm.Close) | $($nm.RSI14) ($($nm.PrevRSI14)) | $($nm.VolRatio)x | $($nm.RiskPct)% | $($missing -join ', ') |")
  }
}
$md.Add("")
$md.Add("*Educational paper-trading simulation only — not SEBI-registered investment advice.*")

$md -join "`r`n" | Set-Content -Path $journalPath -Encoding UTF8

# Console summary
Write-Output "--- SUMMARY ---"
if ($closedEvents.Count -gt 0) { $closedEvents | ForEach-Object { Write-Output $_ } }
if ($openedEvents.Count -gt 0) { $openedEvents | ForEach-Object { Write-Output $_ } }
if ($skipReason) { Write-Output $skipReason }
Write-Output "4/4 Affordable matches: $($qualified.Count) | Near-misses (3/4): $($nearMisses.Count) | Open positions: $($openTrades.Count)"
Write-Output "Journal written to: $journalPath"
Write-Output "Scan CSV written to: $scanCsvPath"
