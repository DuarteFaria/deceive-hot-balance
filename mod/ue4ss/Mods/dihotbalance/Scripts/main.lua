-- DIHotBalance: change balance values and per-player stats in the middle of a match.
-- Tools append one JSON request per line to Data/commands.jsonl ({"rid", "cmd", "args"}) and read
-- the reply with the same rid from Data/results.jsonl. The commands are documented in README.md.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)[/\\][Ss]cripts[/\\]")
package.path = root .. "/Scripts/?.lua;" .. package.path
local json = require("json")
local balance = require("balance")

local function log(text) print("[DIHotBalance] " .. text .. "\n") end
local function fail(message) error(message, 0) end

-- One game-thread job at a time. LoopAsync and ExecuteWithDelay run on the mod's own thread, where
-- ExecuteInGameThread changes the mod's Lua state; in UE4SS 3.0.1 that corrupts it while one of its
-- jobs runs on the game thread (it crashed DIRadar three times, 2026-12-07/08). A job that never ran
-- is given up after 10 s; if it runs after all, it leaves the newer job's turn alone. ExecuteInGameThread
-- itself sometimes throws ("lua state has no instance"); uncaught, that would end the loop that called
-- it for good, so it's returned instead.
local turn
local function busy() return turn and os.time() - turn.at < 10 end
local function queue(job)
    local mine = { at = os.time() }
    turn = mine
    local queued, err = pcall(ExecuteInGameThread, function()
        local ok, err = pcall(job)
        if turn == mine then turn = nil end
        if not ok then log("game-thread job failed: " .. tostring(err)) end
    end)
    if not queued then turn = nil end
    return queued, err
end

local function read(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("a")
    file:close()
    return (text:gsub("^\239\187\191", ""))
end

local function write(path, text, mode)
    local file = assert(io.open(path, mode or "wb"))
    file:write(text)
    file:close()
end

-- Briefcase keeps each server's profile in its instance folder, next to ue4ss. A manual install
-- uses DeceiveInc/CommunityBalanceProfile.json (the working directory is Win64).
local instance = root:match("^(.*)[/\\][Uu][Ee]4[Ss][Ss][/\\][Mm]ods[/\\]")
local ACTIVE = instance .. "/CommunityBalanceProfile.json"
if not read(ACTIVE) then ACTIVE = "../../CommunityBalanceProfile.json" end
local PROFILES = instance .. "/HotProfiles/"
local CATALOG = "../../Community Balance Template/CommunityBalanceProfile.default.json"
local DATA = root .. "/Data/"
local COMMANDS, RESULTS, BACKUP = DATA .. "commands.jsonl", DATA .. "results.jsonl", DATA .. "base-profile.json"

-- ADeceiveIncPlayerController::Server_RequestCommunityBalanceProfile_Implementation sends the
-- profile once per controller and sets this native flag; clearing it allows another send.
-- Re-check the offset after a game update.
RegisterCustomProperty({
    Name = "DIHB_ProfileSent",
    Type = PropertyTypes.ByteProperty,
    BelongsToClass = "/Script/DeceiveInc.DeceiveIncPlayerController",
    OffsetInternal = 0x938,
})

local classes = {}
local function class(path)
    classes[path] = classes[path] or StaticFindObject(path)
    return classes[path]
end

local function each(class_name, fn)
    local count = 0
    for _, object in ipairs(FindAllOf(class_name) or {}) do
        if object:IsValid() then fn(object); count = count + 1 end
    end
    return count
end

local function name_of(object) return object:GetFName():ToString() end

-- FindFirstOf and FindAllOf walk every object in the game, 15-40 ms of a 33 ms server frame, so the
-- calls made every tick go through the game instance (it lives as long as the process) instead.
local statics = StaticFindObject("/Script/Engine.Default__GameplayStatics")
local NONE = { IsValid = function() return false end }
local game_instance
local function game_state()
    if not (game_instance and game_instance:IsValid()) then game_instance = FindFirstOf("GameInstance") end
    return statics:GetGameState(game_instance)
end

local function match_state()
    local state = game_state()
    return state:IsValid() and state:IsA(class("/Script/DeceiveInc.DeceiveIncMatchGameState")) and state or NONE
end

local function each_spy(fn)
    local state = game_state()
    if not state:IsValid() then return end
    local players = state.PlayerArray
    for i = 1, players:GetArrayNum() do
        local player = players[i]
        local spy = player:IsValid() and player.OwnedSpy
        if spy and spy:IsValid() then fn(spy) end
    end
end

local function player_controlled(actor)
    return actor:IsValid() and actor:IsA(class("/Script/Engine.Pawn")) and actor:IsPlayerControlled()
end

local function is_weapon(tool) return tool:IsA(class("/Script/DeceiveInc.ProjectileWeapon")) end

local function health_of(actor) return actor:GetComponentByClass(class("/Script/DeceiveInc.HealthComponent")) end

-- Players' games keep their own predicted clip, so they get a server reload; AI weapons fill directly.
local function refill(weapon)
    if player_controlled(weapon:GetOwner()) then weapon:ServerReload() else weapon:NetMulticast_FillUpMagazine() end
end

-- Live spies, with what a request can target them by.
local function spies()
    local list = {}
    each_spy(function(spy)
        local state = spy.PlayerState
        list[#list + 1] = {
            object = spy,
            address = spy:GetAddress(),
            -- GetPlayerName() returns a temporary string UE4SS reads after it is freed.
            name = state:IsValid() and state.PlayerNamePrivate:ToString() or name_of(spy),
            -- Bots share names, so the end of the spy's object number tells them apart. Not all
            -- digits, or the CLI would read it as a number.
            id = (name_of(spy:GetClass()):match("^BPSpy_([^_]+)") or "spy"):lower() .. "-" .. name_of(spy):match("(%d%d?%d?%d?%d?)$"),
            agent = name_of(spy:GetClass()):match("^BPSpy_([^_]+)") or "",
            bot = not spy:IsPlayerControlled(),
        }
    end)
    return list
end

local function tools_by_owner()
    local tools = {}
    each("BaseSpyTool", function(tool)
        local owner = tool:GetOwner()
        if owner:IsValid() then
            local address = owner:GetAddress()
            tools[address] = tools[address] or {}
            table.insert(tools[address], tool)
        end
    end)
    return tools
end

local function selects(target, spy)
    return target.all
        or (target.player ~= nil and (spy.name:lower() == target.player:lower() or spy.id == target.player:lower()))
        or (target.agent ~= nil and spy.agent:lower() == target.agent:lower())
end

-- Drawing the weapon again makes the player's game re-read its stats; `between` runs while the
-- weapon is put away. A player holding something else gets the new stats on their next draw.
local WEAPON_SLOT = 0
local function swap(pawn, between)
    local loadout = pawn:GetComponentByClass(class("/Script/DeceiveInc.ToolLoadoutComponent"))
    if not loadout:IsValid() or loadout:GetCurrentHandToolSlot() ~= WEAPON_SLOT then return false end
    loadout:SelectHandToolFromSlot(loadout.SelectableSlotGadget1:IsValid() and 1 or 2, true, false)
    local function draw_again()
        if busy() then return ExecuteWithDelay(50, draw_again) end
        local queued, err = queue(function()
            between()
            if loadout:IsValid() then loadout:SelectHandToolFromSlot(WEAPON_SLOT, true, false) end
        end)
        if not queued then log("queueing a weapon swap failed: " .. tostring(err)) end
    end
    ExecuteWithDelay(400, draw_again)
    return true
end

-- Profiles ------------------------------------------------------------------------------------

local catalog = json.decode(assert(read(CATALOG), "missing " .. CATALOG))
local base_text   -- the active profile as it was before the first timed change, while any is active
local effects = {} -- active balance changes and player effects, in the order they were added
local pending = {} -- controller address -> { swap, acked } until that player's game has applied the reload
local pending_since -- when the reload players are applying started
local reload_wanted = false -- a reload asked for while players were still applying the previous one
local originals = {} -- "address:stat" -> { value = the game's own value, set = what we last wrote }
local modifiers = {} -- health component address -> the damage modifier we added

-- The game just reset this object's stats, so player effects rebase on the new values.
local function forget(address)
    local prefix = address .. ":"
    for key in pairs(originals) do
        if key:sub(1, #prefix) == prefix then originals[key] = nil end
    end
end

local function refresh(tool)
    tool:UpdateStatsFromBalancingTable()
    forget(tool:GetAddress())
end

local leftover = read(BACKUP)
if leftover then
    write(ACTIVE, leftover)
    os.remove(BACKUP)
    log("restored the profile a previous run left changed")
end
local loaded = json.decode(read(ACTIVE) or '{"overrides": []}') -- what the game last loaded

-- Spies read their max health on spawn and revive, so living spies get the new pool directly.
local function apply_health(pool)
    local revive_class = class("/Script/DeceiveInc.ReviveSpyConditionComponent")
    each_spy(function(spy)
        local health = health_of(spy)
        if not health:IsValid() or health.bIsDead then return end
        local revive = spy:GetComponentByClass(revive_class)
        local max = pool[math.min(revive:IsValid() and revive.CurrentReviveCount or 0, 3) + 1]
        local ratio = health.Health / health.MaxHealth
        health:SetMaxHealth(max)
        health:SetHealth(max * ratio)
        forget(health:GetAddress())
    end)
end

-- Make the game re-read the active profile and push it to every player mid-match. One reload runs
-- at a time: an acknowledgement doesn't say which reload it answers, and a weapon swap must not
-- give the server stats the player's game doesn't have yet.
local function reload()
    if next(pending) then
        reload_wanted = true
        return
    end
    local profile = json.decode(read(ACTIVE))
    local swap_weapons = balance.changes_weapons(loaded, profile)
    loaded = profile
    pending_since = os.time()
    each("DIBalancingManagerSubsytem", function(subsystem) subsystem:HandleAssetLoadCompleted() end)
    each("DeceiveIncPlayerController", function(controller)
        controller.DIHB_ProfileSent = 0
        controller:Server_RequestCommunityBalanceProfile()
        pending[controller:GetAddress()] = { swap = swap_weapons }
    end)
    -- The anti-cheat kicks a player whose game reports more damage than the server's, so players'
    -- weapons keep their old stats on the server until their game has redrawn them.
    each("BaseSpyTool", function(tool)
        if not (swap_weapons and is_weapon(tool) and player_controlled(tool:GetOwner())) then refresh(tool) end
    end)
    each("ProjectileWeapon", function(weapon)
        if not player_controlled(weapon:GetOwner()) then weapon:NetMulticast_FillUpMagazine() end
    end)
    apply_health(balance.health_pool(catalog, profile))
    log("reloaded " .. tostring(profile.profileName) .. (swap_weapons and " (weapon settings changed)" or ""))
end

-- Write the base profile plus every active balance change, then reload.
local function sync_profile()
    local requests = {}
    for _, effect in ipairs(effects) do
        if effect.kind == "balance" then requests[#requests + 1] = effect.request end
    end
    if #requests > 0 then
        if not base_text then
            base_text = read(ACTIVE)
            write(BACKUP, base_text)
        end
        write(ACTIVE, json.encode(balance.layer(catalog, json.decode(base_text), requests)))
    elseif base_text then
        write(ACTIVE, base_text)
        base_text = nil
        os.remove(BACKUP)
    end
    reload()
end

local function reload_if_wanted()
    if not next(pending) and reload_wanted then
        reload_wanted = false
        reload()
    end
end

local function settle(key)
    pending[key] = nil
    reload_if_wanted()
end

-- Players who never acknowledge (left, still loading) stop holding up the next reload; the server
-- catches their weapons up.
local function expire_pending()
    if not next(pending) or os.time() - pending_since < 10 then return end
    pending = {}
    each("ProjectileWeapon", function(weapon)
        if player_controlled(weapon:GetOwner()) then refresh(weapon) end
    end)
    log("gave up waiting for players to apply the profile")
    reload_if_wanted()
end

RegisterHook("/Script/DeceiveInc.DeceiveIncPlayerController:Server_AcknowledgeCommunityBalanceProfile",
    function(context)
        local controller = context:get()
        local key = controller:GetAddress()
        local request = pending[key]
        if not request or request.acked then return end
        request.acked = true
        local pawn = controller.Pawn
        if not pawn:IsValid() then return settle(key) end
        -- A refill that reached the player's game before it applied the profile would use the old
        -- magazine size, so players' weapons refill on this acknowledgement.
        local weapons, tools = {}, tools_by_owner()
        for _, owner in ipairs({ pawn, controller }) do
            for _, tool in ipairs(tools[owner:GetAddress()] or {}) do
                if is_weapon(tool) then weapons[#weapons + 1] = tool end
            end
        end
        local function update()
            for _, weapon in ipairs(weapons) do
                if weapon:IsValid() then
                    if request.swap then refresh(weapon) end
                    refill(weapon)
                end
            end
            settle(key)
        end
        if request.swap and swap(pawn, update) then
            log("redrawing the weapon of " .. name_of(pawn))
        else
            update()
        end
    end)

-- Player effects --------------------------------------------------------------------------------

-- Native floats round what we write, and a magazine only takes whole rounds.
local function differs(a, b) return math.abs(a - b) > 1e-4 * math.max(1, math.abs(b)) end

-- What the active effects want this stat to be, starting from the game's value; nil if none apply.
local function wanted(spy, stat, own)
    local value, touched = own, false
    for _, effect in ipairs(effects) do
        if effect.stat == stat and selects(effect.target, spy) then
            value = effect.value or value * effect.multiply
            touched = true
        end
    end
    return touched and value or nil
end

-- Keep one live property where the effects want it, and give the game's value back once none apply.
-- The game resets these on respawn, revive and reload; a value we did not write marks that.
local function enforce(key, spy, stat, get, set)
    local record, current = originals[key], get()
    if record and differs(current, record.set) then record = nil end
    local own = record and record.value or current
    local want = wanted(spy, stat, own)
    if want == nil then
        if record then set(own) end
        originals[key] = nil
        return
    end
    if differs(want, current) then set(want) end
    originals[key] = { value = own, set = get() }
end

local TOOL_STATS = { cooldown = true, magazine = true, damage_dealt = true }
local function enforce_all()
    -- Finding tools walks every object, so only when a tool stat has an effect or a value to give back.
    local scan = false
    for _, effect in ipairs(effects) do scan = scan or effect.kind == "effect" and TOOL_STATS[effect.stat] end
    for key in pairs(originals) do scan = scan or not key:match(":max_health$") end
    local tools = scan and tools_by_owner() or {}
    for _, spy in ipairs(spies()) do
        local health = health_of(spy.object)
        if health:IsValid() and not health.bIsDead then
            local address = health:GetAddress()
            enforce(address .. ":max_health", spy, "max_health", function() return health.MaxHealth end, function(max)
                local ratio = health.Health / health.MaxHealth
                health:SetMaxHealth(max)
                health:SetHealth(max * ratio)
            end)
            local multiplier, modifier = wanted(spy, "damage_taken", 1), modifiers[address]
            if multiplier and not modifier then
                modifier = StaticConstructObject(class("/Script/DeceiveInc.DamageModifier"), health)
                health:AddDamageModifier(spy.object, modifier)
                modifiers[address] = modifier
            end
            if multiplier then
                modifier.Multipliers = multiplier
            elseif modifier then
                health:RemoveDamageModifier(modifier)
                modifiers[address] = nil
            end
        end
        for _, tool in ipairs(tools[spy.address] or {}) do
            local address = tool:GetAddress()
            local cooldown = tool:GetToolCooldownComponent()
            if cooldown:IsValid() then
                enforce(address .. ":cooldown", spy, "cooldown",
                    function() return cooldown.CooldownDuration end,
                    function(value) cooldown.CooldownDuration = value end)
            end
            if is_weapon(tool) then
                enforce(address .. ":magazine", spy, "magazine",
                    function() return tool.MagazineSize end,
                    function(value)
                        local size = math.floor(value + 0.5)
                        if size ~= tool.MagazineSize then
                            tool.MagazineSize = size
                            refill(tool)
                        end
                    end)
                tool.DamageBehaviors:ForEach(function(index, element)
                    local behavior = element:get()
                    enforce(address .. ":damage:" .. index, spy, "damage_dealt",
                        function() return behavior.Damage end,
                        function(value) behavior.Damage = value end)
                end)
            end
        end
    end
end

-- Commands --------------------------------------------------------------------------------------

local function string_arg(args, name)
    local value = args[name]
    if value ~= nil and type(value) ~= "string" then fail(name .. " must be a string") end
    return value
end

local function number_arg(args, name, required)
    local value = args[name]
    if value == nil and not required then return nil end
    if type(value) ~= "number" then fail(name .. " must be a number") end
    return value
end

local function target_arg(args)
    local target = { player = string_arg(args, "player"), agent = string_arg(args, "agent"), all = args.all == true }
    if not (target.player or target.agent or target.all) then fail("give a player, an agent or all=true") end
    local found = false
    for _, spy in ipairs(spies()) do found = found or selects(target, spy) end
    if target.player and not found then fail("no player named " .. target.player) end
    return target
end

local next_id = 0
local function add_effect(args, effect)
    local id = args.id
    if id == nil then
        next_id = next_id + 1
        id = "e" .. next_id
    end
    effect.id = tostring(id)
    local duration = number_arg(args, "duration")
    effect.expires = duration and os.time() + duration
    local replaced
    for index, existing in ipairs(effects) do
        if existing.id == effect.id then replaced = table.remove(effects, index); break end
    end
    effects[#effects + 1] = effect
    return effect, replaced
end

local commands = {}

function commands.players(args)
    local tools = args.detail and tools_by_owner()
    local revive_class = class("/Script/DeceiveInc.ReviveSpyConditionComponent")
    local list = {}
    for _, spy in ipairs(spies()) do
        local health = health_of(spy.object)
        local revive = spy.object:GetComponentByClass(revive_class)
        local entry = {
            id = spy.id, name = spy.name, agent = spy.agent, bot = spy.bot,
            alive = not health.bIsDead, health = health.Health, max_health = health.MaxHealth,
            revives = revive:IsValid() and revive.CurrentReviveCount or 0,
            effects = {},
        }
        local location = spy.object:K2_GetActorLocation()
        entry.location = { x = math.floor(location.X), y = math.floor(location.Y), z = math.floor(location.Z) }
        for _, effect in ipairs(effects) do
            if effect.target and selects(effect.target, spy) then table.insert(entry.effects, effect.id) end
        end
        if tools then
            entry.tools = {}
            for _, tool in ipairs(tools[spy.address] or {}) do
                local info = { class = name_of(tool:GetClass()) }
                local cooldown = tool:GetToolCooldownComponent()
                if cooldown:IsValid() then info.cooldown = cooldown.CooldownDuration end
                if is_weapon(tool) then
                    info.magazine = tool.MagazineSize
                    info.clip = tool:GetBulletsInCurrentMagazine()
                    info.damage = {}
                    tool.DamageBehaviors:ForEach(function(_, element)
                        local behavior = element:get()
                        info.damage[behavior.BehaviorName:ToString()] = behavior.Damage
                    end)
                end
                table.insert(entry.tools, info)
            end
        end
        list[#list + 1] = entry
    end
    return list
end

-- Every spy weapon (and ownerless weapon) on the server, to check what a weapon swap left behind.
function commands.weapons()
    local spy_class = class("/Script/DeceiveInc.Spy")
    local list = {}
    each("ProjectileWeapon", function(weapon)
        local owner = weapon:GetOwner()
        if owner:IsValid() and not owner:IsA(spy_class) then return end
        list[#list + 1] = {
            class = name_of(weapon:GetClass()),
            owner = owner:IsValid() and name_of(owner) or nil,
            clip = weapon:GetBulletsInCurrentMagazine(),
            magazine = weapon.MagazineSize,
        }
    end)
    return list
end

function commands.effects()
    local list = {}
    for _, effect in ipairs(effects) do
        list[#list + 1] = {
            id = effect.id, kind = effect.kind, request = effect.request, target = effect.target,
            stat = effect.stat, value = effect.value, multiply = effect.multiply,
            seconds_left = effect.expires and effect.expires - os.time(),
        }
    end
    return list
end

-- A balance-profile change: { agent?, table?, row?, field? (globs), value | multiply | add, duration?, id? }
function commands.balance(args)
    if not read(ACTIVE) then fail("this server has no community balance profile at " .. ACTIVE) end
    local request = {
        agent = string_arg(args, "agent"), table = string_arg(args, "table"),
        row = string_arg(args, "row"), field = string_arg(args, "field"),
        value = number_arg(args, "value"), multiply = number_arg(args, "multiply"), add = number_arg(args, "add"),
    }
    local given = (request.value and 1 or 0) + (request.multiply and 1 or 0) + (request.add and 1 or 0)
    if given ~= 1 then fail("give exactly one of value, multiply or add") end
    local changes = balance.resolve(catalog, loaded, request)
    if #changes == 0 then fail("no numeric balance setting matches") end
    local effect = add_effect(args, { kind = "balance", request = request })
    sync_profile()
    local values = balance.values(json.decode(read(ACTIVE))) -- the game may still be finishing the last reload
    for _, change in ipairs(changes) do change.value = values[balance.key(change)] end
    return { id = effect.id, changes = changes }
end

-- A per-player stat change: { player | agent | all, stat, value | multiply, duration?, id? }
local PLAYER_STATS = { max_health = true, magazine = true, cooldown = false, damage_dealt = false, damage_taken = false } -- true: also takes a value

function commands.effect(args)
    local target = target_arg(args)
    local stat = string_arg(args, "stat")
    if PLAYER_STATS[stat] == nil then fail("stat must be one of max_health, magazine, cooldown, damage_dealt, damage_taken") end
    local value, multiply = number_arg(args, "value"), number_arg(args, "multiply")
    if (value == nil) == (multiply == nil) then fail("give value or multiply") end
    if value and not PLAYER_STATS[stat] then fail(stat .. " takes multiply") end
    -- A player's own game computes their shot damage, and the anti-cheat kicks them when it is
    -- above the server's. Lowering damage taken is untested for the same reason.
    if stat == "damage_dealt" and multiply < 1 then fail("damage_dealt can only go up; a lower value gets the player kicked") end
    if stat == "damage_taken" and multiply < 1 then fail("damage_taken can only go up; raise max_health to make a player tougher") end
    local effect, replaced = add_effect(args, { kind = "effect", target = target, stat = stat, value = value, multiply = multiply })
    if replaced and replaced.kind == "balance" then sync_profile() end
    return { id = effect.id }
end

local RESOURCES = {
    Ammo = 1, Health = 2, Intel = 3, Keycard_Green = 4, Keycard_Blue = 5, Keycard_Purple = 6, Keycard_Orange = 7,
    Mission_Objective = 8, Charge_BouncingMat = 9, Charge_UmbrellaShield = 10, Charge_Turret = 11,
    Charge_Scrambler = 12, Charge_HackTrap = 13, Charge_Drone = 14, Charge_DroneDart = 15, Charge_GooPod = 16,
    Charge_Tripwire = 17, Charge_SpyGlass = 18, Charge_OcclusionGadget = 19, Charge_SoundMachine = 20,
    Charge_NPCBug = 21, Charge_Active = 22, Charge_HealthConsumable = 23, Charge_OverchargedNavmode = 24,
}

local actions = {}

function actions.heal(spy, _, args)
    local health = health_of(spy.object)
    if health.bIsDead then return false end
    if args.amount then health:Heal(args.amount) else health:FullHeal() end
end

-- Real damage: SetHealth changes only the server's value, while players' games show the replicated
-- HealthInfo that the damage path updates.
function actions.hurt(spy, _, args)
    local health = health_of(spy.object)
    if health.bIsDead then return false end
    statics:ApplyDamage(spy.object, math.min(args.amount, health.Health - 1), nil, nil, nil)
    return { health = health.Health }
end

function actions.refill(_, tools)
    for _, tool in ipairs(tools) do
        if is_weapon(tool) then refill(tool) end
    end
end

function actions.reset_cooldowns(_, tools)
    for _, tool in ipairs(tools) do
        local cooldown = tool:GetToolCooldownComponent()
        if cooldown:IsValid() then cooldown:CancelCooldownMulticast() end
    end
end

-- Resources stop at their maximum (one turret, for example), so the maximum grows to make room.
function actions.give(spy, _, args)
    local resources = spy.object:GetComponentByClass(class("/Script/DeceiveInc.GameplayResourcesComponent"))
    local resource, amount = RESOURCES[args.resource], math.floor(args.amount)
    local before, max = resources:GetResourceAmount(resource), resources:GetMaxAmount(resource)
    if before + amount > max then resources:AddMaxAmountPowerup(resource, before + amount - max, 0) end
    resources:AddResource(resource, amount, false)
    return { before = before, after = resources:GetResourceAmount(resource), max = resources:GetMaxAmount(resource) }
end

function actions.swap(spy) swap(spy.object, function() end) end

-- An instant change: { action, player | agent | all, amount?, resource? } or { action = "add_time", seconds }
function commands.action(args)
    local action = string_arg(args, "action")
    if action == "add_time" then
        local seconds = math.floor(number_arg(args, "seconds", true))
        game_state():AddTimeToPhase(seconds)
        return { seconds = seconds }
    end
    local handler = actions[action] or fail("action must be one of heal, hurt, refill, reset_cooldowns, give, swap, add_time")
    number_arg(args, "amount", action == "hurt" or action == "give")
    if action == "give" and not RESOURCES[args.resource] then fail("unknown resource " .. tostring(args.resource)) end
    local target = target_arg(args)
    local tools, results = tools_by_owner(), {}
    for _, spy in ipairs(spies()) do
        if selects(target, spy) then
            results[#results + 1] = { player = spy.name, result = handler(spy, tools[spy.address] or {}, args) }
        end
    end
    return { players = results }
end

local function location_of(actor)
    local location = actor:K2_GetActorLocation()
    return { X = location.X, Y = location.Y, Z = location.Z }
end

-- The engine refuses a spot inside a wall or another character and nudges into nearby free space;
-- a few spots around the target cover a crowded one. False when none fits.
local TELEPORT_OFFSETS = { { 0, 0 }, { 120, 0 }, { -120, 0 }, { 0, 120 }, { 0, -120 } }
local function teleport(actor, spot, rotation)
    rotation = rotation or actor:K2_GetActorRotation()
    for _, offset in ipairs(TELEPORT_OFFSETS) do
        local destination = { X = spot.X + offset[1], Y = spot.Y + offset[2], Z = spot.Z }
        if actor:K2_TeleportTo(destination, { Pitch = rotation.Pitch, Yaw = rotation.Yaw, Roll = rotation.Roll }) then
            return true
        end
    end
    return false
end

-- Where the spy ended up, since a crowded spot means landing next to it.
local function moved(spy, ok)
    local location = location_of(spy.object)
    return { player = spy.name, moved = ok, location = { x = math.floor(location.X), y = math.floor(location.Y), z = math.floor(location.Z) } }
end

local function living(target)
    local list = {}
    for _, spy in ipairs(spies()) do
        local health = health_of(spy.object)
        if selects(target, spy) and health:IsValid() and not health.bIsDead then list[#list + 1] = spy end
    end
    return list
end

-- Bots can share a name, so a lookup that must find one spy refuses an ambiguous name.
local function living_player(name)
    local found = living({ player = name })
    if #found == 0 then fail("no living player named " .. name) end
    if #found > 1 then fail(#found .. " living players are named " .. name) end
    return found[1]
end

local function coordinate(args, name)
    local value = number_arg(args, name, true)
    if math.abs(value) > 1e6 then fail(name .. " is outside the map") end
    return value
end

-- { player | agent | all, to = player } or { player | agent | all, x, y, z }
function commands.teleport(args)
    local target, to = target_arg(args), string_arg(args, "to")
    local anchor = to and living_player(to)
    local spot = anchor and location_of(anchor.object)
        or { X = coordinate(args, "x"), Y = coordinate(args, "y"), Z = coordinate(args, "z") }
    local result = {}
    for _, spy in ipairs(living(target)) do
        if not (anchor and spy.address == anchor.address) then
            result[#result + 1] = moved(spy, teleport(spy.object, spot))
        end
    end
    return result
end

-- { player, with = player }. The second player only moves once the first has.
function commands.swap_places(args)
    local first = living_player(string_arg(args, "player") or fail("give a player"))
    local second = living_player(string_arg(args, "with") or fail("give with=<player>"))
    if first.address == second.address then fail("a player can't swap with themselves") end
    local first_spot, second_spot = location_of(first.object), location_of(second.object)
    local first_moved = teleport(first.object, second_spot)
    return { moved(first, first_moved), moved(second, first_moved and teleport(second.object, first_spot)) }
end

-- { player | agent | all }: everyone selected moves to where another of them stood. A random order
-- rotated by one, so nobody stays put.
function commands.shuffle(args)
    local group = living(target_arg(args))
    if #group < 2 then fail("shuffle needs at least two living players") end
    for index = #group, 2, -1 do
        local other = math.random(index)
        group[index], group[other] = group[other], group[index]
    end
    local spots = {}
    for index, spy in ipairs(group) do spots[index] = location_of(spy.object) end
    local result = {}
    for index, spy in ipairs(group) do
        result[#result + 1] = moved(spy, teleport(spy.object, spots[index % #group + 1]))
    end
    return result
end

-- Map hop -------------------------------------------------------------------------------------
-- Saves the match, travels to another map (clients follow and log in again) and rebuilds the
-- progress there: everyone back with their loadout, the match started, terminals replayed, the vault
-- opened, the clock, and who is out. Extraction phases come back as an open vault.

local PHASES = { [0] = "LOADING", "PREGAME", "POSING_SPY_INTRO", "VAULT_LOCKED", "VAULT_UNLOCKED",
    "EXTRACTION_ARRIVING", "EXTRACTION_ARRIVED", "RESULT_SCREEN", "GAME_FINISHED" }
local PHASE_INDEX = {}
for index, name in pairs(PHASES) do PHASE_INDEX[name] = index end
local VAULT_LOCKED, VAULT_UNLOCKED = 3, 4
local pending_hop -- saved by `hop`, waiting for its destination map to load
local hop -- the saved match being rebuilt on this map

local function resources_component(spy)
    return spy.object:GetComponentByClass(class("/Script/DeceiveInc.GameplayResourcesComponent"))
end

-- Everything a player can hold as a resource, zeros included: gadget charges, keycards, intel, ammo,
-- powerup modules ("chips").
local function resources_of(spy)
    local resources, held = resources_component(spy), {}
    if not resources:IsValid() then return held end
    for resource = 1, 44 do
        if resources:GetMaxAmount(resource) > 0 then
            held[#held + 1] = { resource = resource, amount = resources:GetResourceAmount(resource) }
        end
    end
    return held
end

-- A player's loadout picks (FPlayerAgentSelectionInfo). The intro spawns each agent from these, and
-- after a hop players' games send the lobby's selection instead of their own.
local SELECTION_IDS = { "AgentSkinId", "IntroPoseId", "WeaponVariant", "WeaponWrapId", "Gadget1", "Gadget1WrapId",
    "Gadget2", "Gadget2WrapId", "ActiveVariant", "PassiveVariant" }

local function read_id(id) return { type = id.PrimaryAssetType.Name:ToString(), name = id.PrimaryAssetName:ToString() } end

local function write_id(id, saved)
    id.PrimaryAssetType.Name = FName(saved.type)
    id.PrimaryAssetName = FName(saved.name)
end

local function selection_of(state)
    local selection = state.AgentSelection
    local saved = { agent = read_id(selection.AgentId), empty_gadgets = selection.SelectionInfo.bEmptyGadgets,
        deck = selection.SelectionInfo.EquippedDeck }
    for _, field in ipairs(SELECTION_IDS) do saved[field] = read_id(selection.SelectionInfo[field]) end
    return saved
end

local function restore_selection(state, saved)
    local selection = state.AgentSelection
    write_id(selection.AgentId, saved.agent)
    for _, field in ipairs(SELECTION_IDS) do write_id(selection.SelectionInfo[field], saved[field]) end
    selection.SelectionInfo.bEmptyGadgets = saved.empty_gadgets
    selection.SelectionInfo.EquippedDeck = saved.deck
end

local function map_name(state) return name_of(state:GetOuter():GetOuter()) end

-- What a hop has to rebuild on the next map.
local function snapshot()
    local state = match_state()
    if not state:IsValid() then fail("no match running") end
    local revive_class = class("/Script/DeceiveInc.ReviveSpyConditionComponent")
    local players = {}
    for _, spy in ipairs(spies()) do
        local health = health_of(spy.object)
        local revive = spy.object:GetComponentByClass(revive_class)
        players[#players + 1] = {
            name = spy.name, agent = spy.agent, bot = spy.bot, alive = not health.bIsDead,
            health = health.Health, max_health = health.MaxHealth,
            revives = revive:IsValid() and revive.CurrentReviveCount or 0,
            resources = resources_of(spy),
            selection = not spy.bot and spy.object.PlayerState:IsValid() and selection_of(spy.object.PlayerState) or nil,
        }
    end
    local carrier = state.ObjectiveCarrier
    return {
        map = map_name(state),
        phase = PHASES[state.GamePhase],
        time_left = state:GetCurrentPhaseTimeLeftInSeconds(),
        terminals = state:GetVaultTerminalUnlockedCount(),
        terminals_needed = state:GetVaultTerminalUnlockedRequirementCount(),
        carrier = carrier:IsValid() and carrier.PlayerState:IsValid() and carrier.PlayerState.PlayerNamePrivate:ToString() or nil,
        players = players,
    }
end

function commands.snapshot() return snapshot() end

function commands.status()
    local state, match = game_state(), match_state()
    return {
        map = state:IsValid() and map_name(state) or nil,
        ruleset = state:IsValid() and state.CurrentRuleset or nil,
        time_left = state:IsValid() and state:GetCurrentPhaseTimeLeftInSeconds() or nil,
        phase = match:IsValid() and PHASES[match.GamePhase] or nil,
        terminals = match:IsValid() and match:GetVaultTerminalUnlockedCount() or nil,
        terminals_needed = match:IsValid() and match:GetVaultTerminalUnlockedRequirementCount() or nil,
        profile = loaded.profileName,
        profile_path = ACTIVE,
        effects = #effects,
    }
end

-- { map, seamless? }. Seamless travel is off unless asked for: untested in this game.
function commands.hop(args)
    local map = string_arg(args, "map") or fail("give a map, e.g. LVL_Silverreef")
    if not map:match("^[%w_]+$") then fail("map must be a level name like LVL_Silverreef") end
    if hop or (pending_hop and os.time() - pending_hop.saved_at < 60) then fail("a hop is already in progress") end
    local saved = snapshot()
    if PHASE_INDEX[saved.phase] < PHASE_INDEX.POSING_SPY_INTRO then fail("the match hasn't started; change map normally") end
    if PHASE_INDEX[saved.phase] >= PHASE_INDEX.RESULT_SCREEN then fail("the match is already over") end
    saved.destination, saved.saved_at = map, os.time()
    pending_hop = saved
    FindFirstOf("DeceiveIncGameModeBase").bUseSeamlessTravel = args.seamless == true
    StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):ExecuteConsoleCommand(
        match_state(), "servertravel " .. map, nil)
    log("hop to " .. map .. " from " .. saved.phase)
    return saved
end

-- On a new map: the pending hop is rebuilt if this is its destination, otherwise dropped (a failed
-- travel, a match that ended normally). It lives only in memory, so a server restart drops it too.
local function start_hop(state)
    hop = nil
    local saved = pending_hop
    pending_hop = nil
    if not saved then return end
    if map_name(state):lower() ~= saved.destination:lower() or os.time() - saved.saved_at > 60 then
        return log("dropped the hop to " .. saved.destination .. ": this map is " .. map_name(state))
    end
    hop = saved
    hop.target = math.min(PHASE_INDEX[saved.phase], VAULT_UNLOCKED)
    hop.stage, hop.started, hop.tried, hop.selected = "gather", os.time(), {}, {}
    log("rebuilding the hop from " .. saved.map .. " (" .. saved.phase .. ")")
end

local function human_named(name)
    for _, spy in ipairs(living({ all = true })) do
        if not spy.bot and spy.name:lower() == name:lower() then return spy end
    end
end

-- One terminal completion at a time. The game refuses an interaction unless the spy stands at the
-- terminal and can see its screen, so a spy (a bot when possible) is placed in front of it, facing it;
-- a human goes straight back. With the terminal's UseDelay off it disables at once instead of after its
-- 15 s hack, so a completion that hasn't counted after 2 s was refused: it's retried from another
-- distance, and after the last one the terminal is turned off and counted by hand.
local STANCES = { 110, -110, 170, -170 } -- units in front of the screen; negative is behind, in case it faces the other way

local function attempt_terminal(terminal, stance)
    local group = living({ all = true })
    local spy
    for _, candidate in ipairs(group) do spy = spy or (candidate.bot and candidate or nil) end
    spy = spy or group[1]
    if not spy then return false end
    terminal.UseDelay = false
    local location, forward = location_of(terminal), terminal:GetActorForwardVector()
    local side = stance > 0 and 1 or -1
    local spot = { X = location.X + forward.X * stance, Y = location.Y + forward.Y * stance, Z = location.Z + 50 }
    local facing = { Pitch = 0, Yaw = math.deg(math.atan(-forward.Y * side, -forward.X * side)), Roll = 0 }
    local home = location_of(spy.object)
    teleport(spy.object, spot, facing)
    spy.object:ExternalServerCompleteInteraction(terminal:GetInteractableComponent())
    if not spy.bot then teleport(spy.object, home) end
    log("completing terminal " .. name_of(terminal) .. " with " .. spy.name .. " from " .. stance .. " units")
    return true
end

local function replay_terminal(state, terminals, done)
    local last = hop.last_try
    if last and done == last.count then
        if os.time() - last.at < 2 then return true end
        if last.terminal:IsValid() and last.stance < #STANCES then
            last.stance, last.at = last.stance + 1, os.time()
            return attempt_terminal(last.terminal, STANCES[last.stance])
        end
        if last.terminal:IsValid() then
            last.terminal["Turn Off Terminal"](last.terminal)
            state:SetVaultTerminalUnlockedCount(done + 1)
            log("terminal " .. name_of(last.terminal) .. " refused every try; turned off and counted by hand")
        end
        hop.last_try = nil
        return true
    end
    hop.last_try = nil
    -- A disable shows a 5 s announcement, and the game skips the announcement of a terminal disabled
    -- meanwhile; players' games then never turn that terminal off or count it. So 6 s between them.
    if os.time() < (hop.next_terminal_at or 0) then return true end
    for _, terminal in ipairs(terminals) do
        if terminal:IsValid() and not hop.tried[terminal:GetAddress()] then
            hop.tried[terminal:GetAddress()] = true
            hop.next_terminal_at = os.time() + 6
            hop.last_try = { terminal = terminal, count = done, at = os.time(), stance = 1 }
            return attempt_terminal(terminal, STANCES[1])
        end
    end
    return false
end

-- Powerup modules (and their levels) raise other maximums when they're given, so they go back first
-- and no maximum is copied over. Health comes back through the health component, not as a resource.
local HEALTH_RESOURCE = 2
local function is_module(resource) return (resource >= 25 and resource <= 30) or (resource >= 36 and resource <= 40) end

local function restore_resources(spy, saved)
    local resources = resources_component(spy)
    if not resources:IsValid() then return end
    local ordered = {}
    for _, held in ipairs(saved.resources or {}) do
        if held.resource ~= HEALTH_RESOURCE then table.insert(ordered, is_module(held.resource) and 1 or #ordered + 1, held) end
    end
    for _, held in ipairs(ordered) do
        local now = resources:GetResourceAmount(held.resource)
        if held.amount > now then resources:AddResource(held.resource, held.amount - now, false)
        elseif held.amount < now then resources:RemoveResource(held.resource, now - held.amount) end
    end
end

-- Real damage, so players' games see it.
local function take_down(spy, damage)
    statics:ApplyDamage(spy.object, damage, nil, nil, nil)
end

local function restore_living()
    local revive_class = class("/Script/DeceiveInc.ReviveSpyConditionComponent")
    for _, saved in ipairs(hop.players) do
        local spy = not saved.bot and human_named(saved.name)
        if spy then
            local health = health_of(spy.object)
            local revive = spy.object:GetComponentByClass(revive_class)
            if revive:IsValid() then revive.CurrentReviveCount = saved.revives end
            restore_resources(spy, saved)
            if saved.alive and saved.health < health.Health then take_down(spy, health.Health - saved.health) end
        end
    end
end

-- Last, since a take-down can end the match (last spy standing). The new map spawns its own bots, so
-- as many bots as were out are taken out again, same names first.
local function restore_deaths()
    for _, saved in ipairs(hop.players) do
        local spy = not saved.bot and not saved.alive and human_named(saved.name)
        if spy then take_down(spy, health_of(spy.object).Health * 10 + 100) end
    end
    local bots = {}
    for _, spy in ipairs(living({ all = true })) do
        if spy.bot then bots[#bots + 1] = spy end
    end
    for _, saved in ipairs(hop.players) do
        if saved.bot and not saved.alive and #bots > 0 then
            local pick = 1
            for index, bot in ipairs(bots) do
                if bot.name:lower() == saved.name:lower() then pick = index end
            end
            local bot = table.remove(bots, pick)
            take_down(bot, health_of(bot.object).Health * 10 + 100)
            log("took out " .. bot.name .. " (" .. saved.name .. " was out)")
        end
    end
end

-- The mod never forces a phase change. UE4SS runs this tick from inside the game's own calls, sometimes
-- in the middle of the engine sending actors to players; a phase change there destroys actors still on
-- that list, and the server crashed reading one. A short phase timer lets the game change phase itself.
local function end_phase_in(state, seconds)
    if hop.timer_set_for ~= state.GamePhase then
        state:SetCurrentPhaseTimeLeftInSeconds(seconds)
        hop.timer_set_for = state.GamePhase
    end
end

-- Moves the rebuild on from the tick.
local function rebuild_hop()
    local state = match_state()
    if not state:IsValid() then return end
    if os.time() - hop.started > 300 then
        log("hop rebuild gave up at stage " .. hop.stage)
        hop = nil
        return
    end
    local phase = state.GamePhase
    if hop.stage == "gather" then
        -- Each human's saved loadout goes into their player state once they have a lobby agent (their
        -- game has sent its own pick by then); the intro spawns agents from it.
        local present = {}
        for _, spy in ipairs(spies()) do
            if not spy.bot then present[spy.name:lower()] = spy end
        end
        for _, saved in ipairs(hop.players) do
            local spy = saved.selection and present[saved.name:lower()]
            if spy and not hop.selected[saved.name:lower()] and spy.object.PlayerState:IsValid() then
                restore_selection(spy.object.PlayerState, saved.selection)
                hop.selected[saved.name:lower()] = true
            end
        end
        if phase > PHASE_INDEX.PREGAME then
            log(hop.timer_set_for and "match started " .. (os.time() - hop.started) .. " s after the map loaded"
                or "the lobby started the match on its own; loadouts may not match")
            hop.stage = "deploy"
            return
        end
        -- Starting the match while any connected human has no lobby agent crashes the server (the lobby
        -- exit writes to every player's agent), so it waits for each one's agent and loadout. Saved
        -- players who never reconnect are waited for 90 s.
        local with_agent, loadout_class = {}, class("/Script/DeceiveInc.ToolLoadoutComponent")
        for _, spy in ipairs(spies()) do
            local loadout = spy.object:GetComponentByClass(loadout_class)
            if spy.object.PlayerState:IsValid() and loadout:IsValid() and loadout:IsLoadoutSpawnComplete() then
                with_agent[spy.object.PlayerState:GetAddress()] = true
            end
        end
        local connected, waiting = {}, false
        each("DIPlayerState", function(player_state)
            if not player_state:GetOwner():IsValid() then return end -- kept for a player who left
            connected[player_state.PlayerNamePrivate:ToString():lower()] = true
            if not player_state.bIsABot and not with_agent[player_state:GetAddress()] then waiting = true end
        end)
        local missing = {}
        for _, saved in ipairs(hop.players) do
            if not saved.bot and not connected[saved.name:lower()] then missing[#missing + 1] = saved.name end
        end
        hop.ready_since = not waiting and (hop.ready_since or os.time()) or nil
        if hop.ready_since and os.time() - hop.ready_since >= 1 and (#missing == 0 or os.time() - hop.started > 90) then
            if #missing > 0 and not hop.timer_set_for then log("hop starting without " .. table.concat(missing, ", ")) end
            end_phase_in(state, 5)
        end
    elseif hop.stage == "deploy" then
        -- The intro spawns the agents that are kept in its first seconds; the rest is a cinematic. Once
        -- every human's agent is equipped and the bots are in (or 5 s passed), the intro is skipped.
        if phase == PHASE_INDEX.POSING_SPY_INTRO and hop.target >= VAULT_LOCKED then
            hop.intro_since = hop.intro_since or os.time()
            local loadout_class = class("/Script/DeceiveInc.ToolLoadoutComponent")
            local spawned, equipped = spies(), true
            for _, spy in ipairs(spawned) do
                local loadout = spy.object:GetComponentByClass(loadout_class)
                if not spy.bot and not (loadout:IsValid() and loadout:IsLoadoutSpawnComplete()) then equipped = false end
            end
            local waited = os.time() - hop.intro_since
            if equipped and waited >= 1 and (#spawned >= #hop.players or waited >= 5) then end_phase_in(state, 1) end
        end
        if phase >= VAULT_LOCKED or hop.target < VAULT_LOCKED then
            restore_living()
            log("players restored " .. (os.time() - hop.started) .. " s after the map loaded")
            hop.stage = hop.target >= VAULT_LOCKED and "terminals" or "done"
        end
    elseif hop.stage == "terminals" then
        -- The terminals spawn a moment after the phase starts.
        local terminals = FindAllOf("BP_VaultUnlockTerminal_C") or {}
        hop.terminals_since = hop.terminals_since or os.time()
        if #terminals == 0 and os.time() - hop.terminals_since < 20 then return end
        local done = state:GetVaultTerminalUnlockedCount()
        if done < hop.terminals and phase == VAULT_LOCKED and replay_terminal(state, terminals, done) then return end
        if done < hop.terminals then log("only " .. done .. " of " .. hop.terminals .. " terminals could be replayed") end
        hop.stage = hop.target >= VAULT_UNLOCKED and "unlock" or "done"
    elseif hop.stage == "unlock" then
        if phase == VAULT_LOCKED then return end_phase_in(state, 1) end
        hop.stage = "done"
    elseif hop.stage == "done" then
        -- The clock goes back once the replay is over, so a nearly spent phase can't run out during it.
        if PHASES[phase] == hop.phase then state:SetCurrentPhaseTimeLeftInSeconds(math.floor(hop.time_left)) end
        restore_deaths()
        log("hop rebuilt " .. (os.time() - hop.started) .. " s after the map loaded: " .. PHASES[phase] .. ", "
            .. state:GetVaultTerminalUnlockedCount() .. " terminal(s)")
        hop = nil
    end
end

function commands.clear(args)
    local id = args.id ~= nil and tostring(args.id) or nil
    if not id and args.all ~= true then fail("give an id or all=true") end
    local kept, removed, balance_removed = {}, 0, false
    for _, effect in ipairs(effects) do
        if args.all == true or effect.id == id then
            removed = removed + 1
            balance_removed = balance_removed or effect.kind == "balance"
        else
            kept[#kept + 1] = effect
        end
    end
    if removed == 0 then fail("no effect " .. id) end
    effects = kept
    if balance_removed then sync_profile() end
    return { removed = removed }
end

-- Switch to HotProfiles/NAME.json for good; active balance changes stay layered on top of it.
function commands.apply(args)
    local name = string_arg(args, "profile")
    if not name or name:find("[/\\]") or name:find("..", 1, true) then fail("profile must be a file name from HotProfiles") end
    local text = read(PROFILES .. name .. ".json") or fail("no profile " .. name .. " in " .. PROFILES)
    local profile = json.decode(text)
    if not balance.valid(profile) then fail(name .. " is not a balance profile (table, row, field and value on every override)") end
    if base_text then
        base_text = text
        write(BACKUP, text)
        sync_profile()
    else
        write(ACTIVE, text)
        reload()
    end
    return { profile = profile.profileName }
end

function commands.reload()
    reload()
    return {}
end

-- The panel's saved directives: a list of { name, cmd, args, ... } that it reads and replaces whole. They live
-- next to HotProfiles, because Briefcase replaces the mod folder (Data included) when it updates the mod.
local PRESETS = instance .. "/HotDirectives.json"
function commands.presets() return json.decode(read(PRESETS) or "[]") end

function commands.save_presets(args)
    local list, count = args.list, 0
    if type(list) ~= "table" then fail("give list=[...]") end
    for _, preset in pairs(list) do
        count = count + 1
        if type(preset) ~= "table" or type(preset.name) ~= "string" or type(preset.cmd) ~= "string" or type(preset.args) ~= "table" then
            fail("every saved directive needs a name, a cmd and args")
        end
    end
    if count ~= #list then fail("list must be a JSON list") end
    write(PRESETS, json.encode(list))
    return {}
end

-- Plumbing --------------------------------------------------------------------------------------

local function handle(line)
    local decoded, request = pcall(json.decode, line)
    if not decoded or type(request) ~= "table" then return log("ignored a malformed request") end
    local command, args = commands[request.cmd], request.args
    local ok, result = false, "unknown command " .. tostring(request.cmd)
    -- The panel's server passes the arguments as text, so a broken body can't break the request around it.
    if type(request.args_text) == "string" then
        decoded, args = pcall(json.decode, request.args_text)
        if not decoded or type(args) ~= "table" then command, result = nil, "arguments must be a JSON object" end
    end
    if command then ok, result = pcall(command, type(args) == "table" and args or {}) end
    write(RESULTS, json.encode({ rid = request.rid, ok = ok, result = ok and result or nil, error = not ok and tostring(result) or nil }) .. "\n", "ab")
    log(tostring(request.cmd) .. (ok and " -> ok" or " -> " .. tostring(result)))
end

-- Effects end with the match. RegisterLoadMapPreHook never fires on this server, so a new game state
-- marks the map change; the profile written back is reloaded once the new match exists.
local map_state, restored = nil, false
local function watch_map()
    local state = game_state()
    local address = state:IsValid() and state:GetAddress() or nil
    if address ~= map_state then
        map_state = address
        effects, originals, modifiers, pending, reload_wanted = {}, {}, {}, {}, false
        if base_text then
            write(ACTIVE, base_text)
            base_text = nil
            os.remove(BACKUP)
            restored = true
        end
        loaded = json.decode(read(ACTIVE) or '{"overrides": []}')
        log("new map; effects cleared")
        if address then start_hop(state) end
    end
    if restored and address then
        restored = false
        reload()
    end
end

local last_error
local function tick()
    watch_map()
    local now, expired_balance = os.time(), false
    for index = #effects, 1, -1 do
        local effect = effects[index]
        if effect.expires and effect.expires <= now then
            table.remove(effects, index)
            expired_balance = expired_balance or effect.kind == "balance"
            log("effect " .. effect.id .. " expired")
        end
    end
    if expired_balance then sync_profile() end
    expire_pending()
    if hop then rebuild_hop() end
    -- Balance effects live in the profile; only player effects and the writes they left need enforcing.
    local enforcing = next(originals) or next(modifiers)
    for _, effect in ipairs(effects) do enforcing = enforcing or effect.kind == "effect" end
    if enforcing then enforce_all() end
end

LoopAsync(500, function()
    if busy() then return false end
    local queued, err = queue(function()
        local ok, err = pcall(tick)
        if not ok and err ~= last_error then log("tick failed: " .. tostring(err)) end
        last_error = not ok and err or nil
    end)
    if not queued then log("queueing the tick failed: " .. tostring(err)) end
    return false
end)

-- Requests written while the mod was not running are stale.
write(COMMANDS, "")
write(RESULTS, "")
local offset, read_error = 0, nil
LoopAsync(100, function()
    if busy() then return false end
    local file = io.open(COMMANDS, "rb")
    if not file then return false end
    -- An error here would end this loop for good, and with it every later command, so it's logged
    -- and the next pass tries again.
    local ok, err = pcall(function()
        local size = file:seek("end")
        if size < offset then offset = 0 end
        if size > offset then
            file:seek("set", offset)
            local complete = file:read(size - offset):match("^.*\n")
            if complete then
                local queued, err = queue(function()
                    for line in complete:gmatch("[^\r\n]+") do
                        local ok, err = pcall(handle, line)
                        if not ok then log("request failed: " .. tostring(err)) end
                    end
                end)
                if not queued then error(err, 0) end
                offset = offset + #complete
            end
        end
    end)
    file:close()
    if not ok and err ~= read_error then log("reading commands failed: " .. tostring(err)) end
    read_error = not ok and err or nil
    return false
end)

log("ready; profile " .. ACTIVE)
