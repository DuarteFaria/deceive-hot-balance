-- Balance-profile math. No UE4SS calls, so it runs (and is tested) outside the game.
local balance = {}

local function key(entry) return entry.table .. "|" .. entry.row .. "|" .. entry.field end
balance.key = key

-- "*" matches anything; everything else is literal and case-insensitive.
local function glob_match(text, pattern)
    local lua_pattern = pattern:lower():gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*")
    return text:lower():find("^" .. lua_pattern .. "$") ~= nil
end

local function belongs_to(entry, agent)
    agent = agent:lower()
    return entry.table:lower():find("_" .. agent .. "_", 1, true) ~= nil
        or entry.row:lower():sub(1, #agent + 1) == agent .. "_"
end

function balance.valid(profile)
    if type(profile) ~= "table" or type(profile.overrides) ~= "table" then return false end
    for _, entry in ipairs(profile.overrides) do
        if type(entry) ~= "table" or type(entry.table) ~= "string" or type(entry.row) ~= "string"
            or type(entry.field) ~= "string" or entry.value == nil then
            return false
        end
    end
    return true
end

function balance.values(profile)
    local values = {}
    for _, entry in ipairs(profile.overrides) do values[key(entry)] = entry.value end
    return values
end

-- Every catalog setting the request selects, with its new value clamped to the game's allowed range.
-- request: agent?, table?, row?, field? (globs) and exactly one of value / multiply / add.
function balance.resolve(catalog, profile, request)
    local current = balance.values(profile)
    local changes = {}
    for _, entry in ipairs(catalog.overrides) do
        if type(entry.value) == "number"
            and (not request.agent or belongs_to(entry, request.agent))
            and glob_match(entry.table, request.table or "*")
            and glob_match(entry.row, request.row or "*")
            and glob_match(entry.field, request.field or "*") then
            local now = current[key(entry)] or entry.value
            local value = request.value or (request.multiply and now * request.multiply) or now + request.add
            local low, high = (entry.allowedRange or ""):match("^(%-?[%d%.]+) to (%-?[%d%.]+)$")
            if low then value = math.max(tonumber(low), math.min(tonumber(high), value)) end
            changes[#changes + 1] = { table = entry.table, row = entry.row, field = entry.field, value = value }
        end
    end
    return changes
end

-- A copy of the profile with the changes applied.
function balance.apply(profile, changes)
    local result, index = {}, {}
    for name, value in pairs(profile) do result[name] = value end
    result.overrides = {}
    local function put(entry)
        local existing = index[key(entry)]
        if existing then
            existing.value = entry.value
        else
            local copy = { table = entry.table, row = entry.row, field = entry.field, value = entry.value }
            result.overrides[#result.overrides + 1] = copy
            index[key(copy)] = copy
        end
    end
    for _, entry in ipairs(profile.overrides) do put(entry) end
    for _, entry in ipairs(changes) do put(entry) end
    return result
end

-- The profile the game should load: the base with each request resolved and applied in order, so a
-- multiply stacks on the requests before it and an expired request simply drops out.
function balance.layer(catalog, base, requests)
    local profile = base
    for _, request in ipairs(requests) do
        profile = balance.apply(profile, balance.resolve(catalog, profile, request))
    end
    return profile
end

-- True when going from one profile to the other changes a weapon setting. Players' games keep
-- their weapon's stats until it is drawn again, so those changes need a weapon swap.
local function weapon_setting(name)
    return name:find("Weapon", 1, true) ~= nil or name:find("Projectile", 1, true) ~= nil
end

function balance.changes_weapons(old, new)
    local before, after = balance.values(old), balance.values(new)
    for name, value in pairs(after) do
        if before[name] ~= value and weapon_setting(name) then return true end
    end
    for name in pairs(before) do
        if after[name] == nil and weapon_setting(name) then return true end
    end
    return false
end

-- Max health for each revive stage. Every agent uses the HealthPool_Low row.
local HEALTH_STAGES = { "HealthPool", "HealthPool_FirstRez", "HealthPool_SecondRez", "HealthPool_ThirdRez" }

function balance.health_pool(catalog, profile)
    local defaults, values = balance.values(catalog), balance.values(profile)
    local pool = {}
    for stage, field in ipairs(HEALTH_STAGES) do
        local name = "DT_SpyShared_HealthPool|HealthPool_Low|" .. field
        pool[stage] = values[name] or defaults[name]
    end
    return pool
end

return balance
