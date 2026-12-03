# Guided in-match test of every DIHotBalance feature. Start a match as Ace (bots are fine), then:
#   powershell -ExecutionPolicy Bypass -File scripts\live-test.ps1 -Player YourName
# -From 9 starts at step 9; -Only 3,12,14 runs just those steps.
# Each step runs its commands, tells you what to check, and asks for pass / fail / skip.
# Everything is saved to dist\live-test.log.
param([Parameter(Mandatory)][string]$Player, [int]$From = 1, [string]$Only = "")

$steps_to_run = @($Only -split "," | Where-Object { $_ } | ForEach-Object { [int]$_ })
$log = Join-Path $PSScriptRoot "..\dist\live-test.log"
New-Item -ItemType Directory -Force (Split-Path $log) | Out-Null
"=== live test $(Get-Date -Format s), player $Player" | Out-File $log -Append -Encoding utf8

function Invoke-Mod([string]$Line) {
    Write-Host "> dihotbalance $Line" -ForegroundColor Cyan
    $output = & python -m dihotbalance @($Line -split ' ') 2>&1 | Out-String
    Write-Host $output
    "> $Line`n$output" | Out-File $log -Append -Encoding utf8
}

$steps = @(
    @{ Title = "Setup"; Before = "Be in a match as Ace."
       Commands = @("apply profile=glass-cannon", "status", "players")
       Check = "status shows the map and profile 'Glass Cannon'; you appear in players as Ace, not a bot." },

    @{ Title = "Balance nerf with automatic redraw"; Before = "Hold your weapon (slot 1), not a gadget."
       Commands = @("balance id=nerf agent=Ace field=*.Damage multiply=0.5 duration=60", "players detail=true")
       Check = "Within ~1 s your weapon switched to a gadget and back BY ITSELF (the mod log says redrawing). Your weapon damage in players is halved (Mod2: 40 -> 20). Now shoot a guard several times, body and head: you must NOT be kicked." },

    @{ Title = "Balance change expires"; Before = "Wait until 60 s have passed since the previous step (hold your weapon)."
       Commands = @("effects", "players detail=true")
       Check = "effects is empty; your damage is back to 40; your weapon swapped by itself again when it expired. Shoot a guard: no kick." },

    @{ Title = "Balance add (magazine)"; Before = ""
       Commands = @("balance id=mag agent=Ace field=MagSize add=3", "players detail=true")
       Check = "magazine is +3 (Mod2: 5 -> 8); the HUD clip shows 8 after the automatic refill; shooting works, no kick." },

    @{ Title = "Clear one change"; Before = ""
       Commands = @("clear id=mag", "players detail=true")
       Check = "magazine back to 5 (players and HUD)." },

    @{ Title = "Player max health"; Before = ""
       Commands = @("effect id=hp player=$Player stat=max_health value=200 duration=60", "players")
       Check = "Your HUD health is 200 (same % as before). Take a hit, then after 60 s it returns to 45 at the same %." },

    @{ Title = "Player cooldowns"; Before = ""
       Commands = @("effect id=cd player=$Player stat=cooldown multiply=0.3 duration=120", "players detail=true")
       Check = "Your tools' cooldowns in players are x0.3 (turret 30 -> 9). Use the turret and Heat Vision: the HUD timer and when you can actually use them again both match the short cooldown." },

    @{ Title = "Player damage taken"; Before = "Note how much health one guard hit normally takes."
       Commands = @("effect id=frail player=$Player stat=damage_taken multiply=3 duration=60")
       Check = "Let a guard shoot you: each hit takes about 3x as much health. Run 'python -m dihotbalance players' in another window if you want the exact numbers." },

    @{ Title = "Player damage dealt"; Before = ""
       Commands = @("effect id=strong player=$Player stat=damage_dealt multiply=2 duration=60", "players detail=true")
       Check = "Your weapon damage in players is doubled (40 -> 80). Shoot guards: they die faster, and you are NOT kicked." },

    @{ Title = "Player magazine"; Before = ""
       Commands = @("effect id=bigmag player=$Player stat=magazine value=12 duration=60", "players detail=true")
       Check = "magazine is 12 in players; the HUD shows 12 after the automatic reload; you can fire all 12 shots." },

    @{ Title = "Clear everything"; Before = ""
       Commands = @("clear all=true", "effects", "players detail=true")
       Check = "effects is empty; damage 40, magazine 5, cooldowns 30 / 35, max health 45." },

    @{ Title = "Hurt and heal"; Before = ""
       Commands = @("action action=hurt player=$Player amount=20", "players", "action action=heal player=$Player", "players")
       Check = "Health went 45 -> 25 -> 45 in players, and the HUD matched each time." },

    @{ Title = "Refill and reset cooldowns"; Before = "Fire a few shots and use the turret and Heat Vision so they are on cooldown."
       Commands = @("action action=refill player=$Player", "action action=reset_cooldowns player=$Player")
       Check = "Your clip is full again (after a reload animation is fine); the turret and Heat Vision are usable right away." },

    @{ Title = "Give gadget charges"; Before = "Look at your turret charge count on the HUD."
       Commands = @("action action=give player=$Player resource=Charge_Turret amount=2")
       Check = "The turret charge count went up by 2 (the result shows before / after / max)." },

    @{ Title = "Add match time"; Before = "Look at the match timer."
       Commands = @("status", "action action=add_time seconds=60", "status")
       Check = "The match timer jumped up by 60 s; time_left in status grew by about 60." },

    @{ Title = "Target everyone"; Before = ""
       Commands = @("effect id=all all=true stat=max_health value=100 duration=30", "players")
       Check = "Every spy, bots included, shows max_health 100. (Ends in 30 s.)" },

    @{ Title = "Map change clears everything"; Before = ""
       Commands = @("effect id=long player=$Player stat=max_health value=200 duration=3600", "balance id=longb agent=Ace field=*.Damage multiply=0.5 duration=3600", "effects")
       Check = "Both effects are listed. Now finish or leave this match and start the next one as Ace, then press Enter and answer the next step." },

    @{ Title = "After the map change"; Before = "Be in the new match as Ace."
       Commands = @("effects", "players detail=true")
       Check = "effects is empty; your damage is the normal 40 and max health 45." },

    @{ Title = "HTTP API"; Before = "In a SECOND PowerShell window run:  python -m dihotbalance serve --token test123   and leave it open."
       Commands = @()
       Http = $true
       Check = "The first request printed your status; the one without a token was refused with 401." },
    @{ Title = "Positions"; Before = ""
       Commands = @("players")
       Check = "Every spy has an id and a location (x, y, z)." },

    @{ Title = "Teleport to a player"; Before = "Stand somewhere far from the bots."; Bot = $true
       Commands = @("teleport player=$Player to={bot}")
       Check = "You appear right next to the bot (moved: true), not inside it or a wall, and can move normally." },

    @{ Title = "Swap places"; Before = "Walk far away from that bot again."; Bot = $true
       Commands = @("players", "swap_places player=$Player with={bot}")
       Check = "You and the bot traded positions; both can move normally afterwards." },

    @{ Title = "Teleport to coordinates"; Before = "Walk away from the bots."; Bot = $true
       Commands = @("teleport player=$Player {coordinates}")
       Check = "You land at (or next to) the spot where that bot was when the step started." },

    @{ Title = "Shuffle everyone"; Before = "If you can, be in the middle of something: hacking a terminal, climbing, or carrying the package."
       Commands = @("players", "shuffle all=true")
       Check = "Everyone, bots included, moved to another spy's position; you can keep playing. Note what happened to the action you were doing." }
)

for ($i = $From; $i -le $steps.Count; $i++) {
    if ($steps_to_run.Count -and $steps_to_run -notcontains $i) { continue }
    $step = $steps[$i - 1]
    Write-Host "`n[$i/$($steps.Count)] $($step.Title)" -ForegroundColor Yellow
    if ($step.Before) { Write-Host "Before: $($step.Before)"; Read-Host "Press Enter when ready" | Out-Null }
    "--- [$i] $($step.Title)" | Out-File $log -Append -Encoding utf8
    if ($step.Bot) {
        # A living bot, the same one each step while it lives, by id since bots share names.
        $spies = & python -m dihotbalance players | Out-String | ConvertFrom-Json
        $bot = $spies | Where-Object { $_.bot -and $_.alive -and (-not $botId -or $_.id -eq $botId) } | Select-Object -First 1
        if (-not $bot) { $bot = $spies | Where-Object { $_.bot -and $_.alive } | Select-Object -First 1 }
        $botId = $bot.id
        Write-Host "Using bot $($bot.name) (id $($bot.id))"
        "bot $($bot.name) id $($bot.id) at $($bot.location | ConvertTo-Json -Compress)" | Out-File $log -Append -Encoding utf8
    }
    foreach ($line in $step.Commands) {
        if ($bot) { $line = $line -replace "\{bot\}", $bot.id -replace "\{coordinates\}", "x=$($bot.location.x) y=$($bot.location.y) z=$($bot.location.z)" }
        Invoke-Mod $line
    }
    if ($step.Http) {
        try {
            $status = Invoke-RestMethod http://127.0.0.1:8787/v1/status -Headers @{ Authorization = "Bearer test123" }
            $text = "with token: " + ($status | ConvertTo-Json -Depth 5)
        } catch { $text = "with token failed: $_" }
        try { Invoke-RestMethod http://127.0.0.1:8787/v1/status | Out-Null; $text += "`nwithout token: NOT refused" }
        catch { $text += "`nwithout token: $($_.Exception.Response.StatusCode.value__)" }
        Write-Host $text
        $text | Out-File $log -Append -Encoding utf8
    }
    Write-Host "Check: $($step.Check)" -ForegroundColor Green
    $answer = Read-Host "Result? p = pass, f = fail, s = skip (add a note after it, e.g. 'f HUD stayed at 5')"
    "RESULT: $answer" | Out-File $log -Append -Encoding utf8
}
Write-Host "`nDone. Results saved to $((Resolve-Path $log).Path)" -ForegroundColor Yellow
