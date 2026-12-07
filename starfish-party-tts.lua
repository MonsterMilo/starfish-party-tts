plugin = {
    name = "starfish-party-tts",
    displayName = "Party TTS",
    command = "ptts",
    prefix = "§9TTS",
    version = "1.0.0",
    minStarfishVersion = "0.1.0-beta.16",
    description = "Sends party chat to a Discord channel for a TTS bot to read aloud.",
    dependencies = {
        { name = "hypixel-mod-api", optional = true },
    },
    readme = [[
# Party TTS

For a Hypixel party in a Discord call where a friend is muted and types instead: their party chat is
posted to a Discord channel, and a TTS bot in the call reads it aloud.

Only one person in the party needs it. It only reads chat you already see and sends nothing to Hypixel.

## Setup (once, about two minutes)

1. **Make a channel.** In your Discord server, make a text channel for it, for example `#party-tts`.
2. **Make a webhook.** Channel settings (the gear) > Integrations > Webhooks > New Webhook > Copy Webhook URL.
   It looks like `https://discord.com/api/webhooks/123.../abc...`.
3. **Paste it into Starfish.** In the Starfish app, open Party TTS's page and paste the link into
   **Discord Webhook**. Keep it private: anyone with it can post in that channel.
4. **Add TTS Bot** to your server (tts.bot), then in Discord type:
   - `/setup` and pick `#party-tts`
   - `/set botignore` and turn it **off** (it skips webhook posts otherwise)
   - `/set xsaid` on, if you want it to say who said each line
5. **Pick who to read (optional).** It reads everyone by default. To read only some friends, turn them on
   under **Your Party** on this page, or type `/ptts pick` in game and click their names. Your party comes from
   the Hypixel Mod API plugin (optional). `/ptts pick <name>` works without it.
6. **Test it.** Join the call, type `/join` in Discord so TTS Bot joins too, then type `/ptts test` in game.
   The bot should say "Party chat test".
7. That's it: sending is on by default. `/ptts` (or **Send Party Chat** on this page) turns it off and on.

Only one person in the party should send, or every line is read twice. Tell your party their chat goes to Discord.

## Commands

- `/ptts` turns sending on or off
- `/ptts pick` lists your party: click who to read
- `/ptts pick <name>` / `/ptts unpick <name>` chooses whose lines are read
- `/ptts test` posts a test line
- `/ptts status` shows if it's on, who is read and the last error
- `/ptts setup` shows these setup steps in chat

## What gets posted

`Party > [MVP+] Jake: rush mid they have no bed` is posted as **Jake** (with his head) saying
`rush mid they have no bed`. Links become "link", long letter runs are cut ("gggggg" to "ggg"),
word list words are swapped (gg = good game), lines over 200 characters are cut, and nobody gets pinged.
The same person saying the same thing twice within 10 seconds is read once. A line Discord can't take
within 15 seconds (too many at once) is dropped.
]],
}

-- Posts chosen party members' Hypixel party chat to a Discord webhook, for a
-- TTS bot in the party's call to read aloud. Only reads lines you already see;
-- sends nothing to Hypixel. Port of the Prism plugin MonsterMilo/party-tts 1.1.0.

-- Constants

local PICKED, ALL_BUT_ME, EVERYONE = "picked", "allButMe", "everyone"
local MAX_CHARS = 200
local DEFAULT_WORDS = "gg=good game, ez=easy, gl=good luck, wp=well played"

-- Discord's webhook limits: 5 posts in 2 s, about 30 a minute per channel.
local LIMIT, WINDOW_MS = 5, 2000
local MINUTE_LIMIT, MINUTE_MS, MINUTE_LOW = 30, 60000, 5
local STALE_MS = 15000       -- a callout read later than this is worse than none
local REPEAT_MS = 10000      -- same person, same words within this: read once
local JOINED_MAX = 400
local PARTY_GAP_MS = 3000    -- Mod API party asks at most this often
local POST_TIMEOUT_MS = 25000

local TOGGLE_KEYS = { "none", "F6", "F7", "F8", "F9", "F10", "NUMPAD0", "NUMPAD1", "NUMPAD2", "NUMPAD3" }

local TLDS = { com = true, net = true, org = true, gg = true, io = true, me = true, tv = true, ws = true, co = true, xyz = true, ly = true }

-- Hypixel's lines when the party changes.
local PARTY_CHANGED = {
    "joined the party", "left the party", "removed from the party", "has disbanded", "has been disbanded",
    "You have joined ", "transferred to", " from the party", "You left the party",
}

-- Small helpers

local cfg = function(key) return starfish.config.get(key) end
local function lower(s) return string.lower(s or "") end
local function strip(s) return (string.gsub(s or "", "§.", "")) end
local function trim(s) return (string.gsub(s or "", "^%s+", ""):gsub("%s+$", "")) end
local function now() return starfish.time.monotonic() end

local function say(text) starfish.chat.info(text) end
local function warn(text) starfish.chat.warning(text) end

-- Reading lines (no game calls, so the test harness can call these directly)

local L = {}

-- Strips "[5:35 PM] " / "[17:35:02] " (a chat mod's timestamp) from the start.
local function stripTime(s)
    local rest = s:match("^%[%d%d?:%d%d%] (.*)$") or s:match("^%[%d%d?:%d%d:%d%d%] (.*)$")
        or s:match("^%[%d%d?:%d%d ?[AaPp][Mm]%] (.*)$") or s:match("^%[%d%d?:%d%d:%d%d ?[AaPp][Mm]%] (.*)$")
    return rest or s
end

-- "[MVP+] Jake [PRO]: words" -> "Jake", "words"
local function who(rest)
    while true do
        local after = rest:match("^%[[^%]]+%] (.*)$")
        if not after then break end
        rest = after
    end
    local name, tail = rest:match("^([%w_]+)(.*)$")
    if not name or #name > 16 then return nil end
    while true do
        local after = tail:match("^ %[[^%]]+%](.*)$")
        if not after then break end
        tail = after
    end
    local words = tail:match("^: (.+)$")
    if not words then return nil end
    return name, words
end
L.who = who

-- A party line (or guild/officer line when guild is on): name, words. nil otherwise.
function L.parse(line, guild)
    if not line then return nil end
    local l = stripTime(trim(strip(line)))
    local rest = l:match("^Party > (.*)$")
    if not rest and guild then rest = l:match("^Guild > (.*)$") or l:match("^Officer > (.*)$") end
    if not rest then return nil end
    local name, words = who(rest)
    if not name then return nil end
    -- a chat mod's count of a stacked repeat ("gg [x6]", "gg (x2)")
    words = words:gsub("%s*%[x%d%d?%d?%d?%]$", ""):gsub("%s*%(x%d%d?%d?%d?%)$", "")
    words = trim(words)
    if words == "" then return nil end
    return name, words
end

local function isLink(token)
    local t = lower(token):gsub("[%.,!%?%)%]]+$", "")
    if t:match("^https?://") or t:match("^www%.") then return true end
    local host, path = t:match("^([%w%-%.]+)(/?.*)$")
    if not host then return false end
    local tld = host:match("%.([%a]+)$")
    return tld ~= nil and TLDS[tld] == true and host:match("^[%w%-]") ~= nil
end

-- Long runs of one letter or mark ("noooooo", "!!!!!!") cut to three; numbers stay whole.
local function cutRuns(s)
    local out, last, count = {}, nil, 0
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == last then count = count + 1 else last, count = c, 1 end
        if count <= 3 or c:match("[%d%s]") then out[#out + 1] = c end
    end
    return table.concat(out)
end

-- "gg=good game, ez=easy" -> { gg = "good game", ez = "easy" }
function L.wordList(text)
    local out = {}
    for pair in string.gmatch(text or "", "[^,]+") do
        local from, to = pair:match("^%s*([^=]-)%s*=%s*(.-)%s*$")
        if from and to and from ~= "" and to ~= "" then
            from = lower(from)
            if from:match("^[%w']+$") then out[from] = to end
        end
    end
    return out
end

-- The words as the voice should say them, or nil when nothing's left to say.
function L.clean(words, list)
    if not words then return nil end
    local s = strip(words)
    -- someone pasted another chat line: just its words
    local pasted = s:match("^Party > (.*)$") or s:match("^Guild > (.*)$") or s:match("^Officer > (.*)$")
    if pasted then
        local _, w = who(pasted)
        if w then s = w end
    end
    s = s:gsub("%S+", function(tok) if isLink(tok) then return "link" end end)
    s = cutRuns(s)
    if list and next(list) then
        s = s:gsub("[%w']+", function(w) return list[lower(w)] end)
    end
    s = trim(s:gsub("%s+", " "))
    if not s:find("[%w\128-\255]") then return nil end
    if #s > MAX_CHARS then
        local cut = 0
        local i = 0
        while true do
            local j = s:find(" ", i + 1, true)
            if not j or j > MAX_CHARS - 3 then break end
            cut, i = j, j
        end
        if cut <= MAX_CHARS / 2 then cut = MAX_CHARS - 2 end
        -- don't end inside a multi-byte character
        local stop = cut - 1
        while stop > 0 and s:byte(stop + 1) and s:byte(stop + 1) >= 128 and s:byte(stop + 1) < 192 do stop = stop - 1 end
        s = s:sub(1, stop) .. "..."
    end
    return s
end

local function jsonString(s)
    local out = s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' elseif c == "\\" then return "\\\\"
        elseif c == "\n" then return "\\n" elseif c == "\r" then return "\\r" elseif c == "\t" then return "\\t" end
        return string.format("\\u%04x", c:byte())
    end)
    return '"' .. out .. '"'
end

local function webhookName(name)
    local n = lower(name)
    return not n:find("discord", 1, true) and not n:find("clyde", 1, true) and n ~= "everyone" and n ~= "here"
end

-- The webhook message: the words, shown as name (nil: "Party chat") with their head, pinging nobody.
function L.post(name, words)
    local shown = name or "Party chat"
    if name and not webhookName(name) then
        shown = "Party chat"
        words = name .. ": " .. words
    end
    local body = '{"content":' .. jsonString(words) .. ',"username":' .. jsonString(shown)
    if name then body = body .. ',"avatar_url":' .. jsonString("https://mc-heads.net/avatar/" .. name .. "/64") end
    return body .. ',"allowed_mentions":{"parse":[]}}'
end

-- A Discord webhook link, or nil.
function L.webhook(text)
    local t = trim(text or "")
    local host, id, token = t:match("^https://([%w%.]*discord[%w]*%.com)/api/webhooks/(%d+)/([%w%-_]+)/?$")
    if not host then
        host, id, token = t:match("^https://([%w%.]*discord[%w]*%.com)/api/v%d+/webhooks/(%d+)/([%w%-_]+)/?$")
    end
    if not host then return nil end
    if #token < 60 then return nil end   -- tokens are 68 long: a shorter one was cut off
    if host ~= "discord.com" and host ~= "discordapp.com" and host ~= "ptb.discord.com" and host ~= "canary.discord.com" then return nil end
    return "https://discord.com/api/webhooks/" .. id .. "/" .. token
end

-- Outbox: lines waiting to be posted, kept to Discord's limits.

local O = { waiting = {}, sent = {}, heard = {}, blockedUntil = 0, dropped = 0 }

local function same(a, b) return a == b end

function O.add(name, words, t)
    while O.heard[1] and t - O.heard[1].at > REPEAT_MS do table.remove(O.heard, 1) end
    local w = trim(words)
    for _, h in ipairs(O.heard) do
        if same(h.name, name) and lower(h.words) == lower(w) then return false end
    end
    O.heard[#O.heard + 1] = { name = name, words = w, at = t }
    O.waiting[#O.waiting + 1] = { name = name, words = words, at = t }
    return true
end

local function prune(t)
    while O.sent[1] and t - O.sent[1] >= MINUTE_MS do table.remove(O.sent, 1) end
end

local function recent(t)
    local n = 0
    for i = #O.sent, 1, -1 do
        if t - O.sent[i] >= WINDOW_MS then break end
        n = n + 1
    end
    return n
end

-- The next post to send now (counted as sent), or nil.
function O.next(t)
    while O.waiting[1] and t - O.waiting[1].at > STALE_MS do
        table.remove(O.waiting, 1)
        O.dropped = O.dropped + 1
    end
    if not O.waiting[1] or t < O.blockedUntil then return nil end
    prune(t)
    local r = recent(t)
    if r >= LIMIT or #O.sent >= MINUTE_LIMIT then return nil end
    -- the last post a limit allows for now takes the same person's waiting lines with it
    local last = r == LIMIT - 1 or #O.sent >= MINUTE_LIMIT - MINUTE_LOW
    local first = table.remove(O.waiting, 1)
    local words = first.words
    while last and O.waiting[1] and same(O.waiting[1].name, first.name)
        and #words + #O.waiting[1].words + 2 <= JOINED_MAX do
        local e = words:sub(-1)
        words = words .. ((e == "." or e == "!" or e == "?") and " " or ". ") .. table.remove(O.waiting, 1).words
    end
    O.sent[#O.sent + 1] = t
    return { name = first.name, words = words, at = first.at }
end

function O.retry(p, ms, t)
    table.insert(O.waiting, 1, p)
    O.blockedUntil = t + ms
end

function O.clear() O.waiting = {} end

-- Settings

local function keyValues()
    local out = {}
    for _, k in ipairs(TOGGLE_KEYS) do out[#out + 1] = { text = k == "none" and "None" or k, value = k } end
    return out
end

local party = { names = {}, askAt = nil, askedAt = -PARTY_GAP_MS, modApi = false, inParty = false, showInChat = false }
pcall(function() party.modApi = starfish.plugins.has("hypixel-mod-api") == true end)
local shownSchema = nil

local function pickedList()
    local out, seen = {}, {}
    for n in string.gmatch(cfg("picked") or "", "[%w_]+") do
        if not seen[lower(n)] then
            seen[lower(n)] = true
            out[#out + 1] = n
        end
    end
    return out
end

local function isPicked(name)
    for _, n in ipairs(pickedList()) do if lower(n) == lower(name) then return true end end
    return false
end

local function setPicked(list)
    starfish.config.set("picked", table.concat(list, ", "))
end

local function memberKey(name) return "member." .. lower(name) end

local function setupStatus()
    if not L.webhook(cfg("webhook")) then
        if trim(cfg("webhook") or "") ~= "" then return "This webhook link is cut off or wrong. Copy it again from Discord and paste it below." end
        return "Step 1: paste your Discord webhook link below. Setup steps: /ptts setup"
    end
    if cfg("send") then return "On. /ptts status shows who is read." end
    return "Off. /ptts turns it back on."
end

local function syncMembers()
    -- member toggles follow the picked list
    for _, n in ipairs(party.names) do
        local want = isPicked(n)
        if cfg(memberKey(n)) ~= want then starfish.config.set(memberKey(n), want) end
    end
end

local function declareSchema()
    local memberSettings = {}
    for _, n in ipairs(party.names) do
        memberSettings[#memberSettings + 1] = { key = memberKey(n), type = "toggle", default = false, label = n, description = "Read " .. n .. "'s lines." }
    end
    local partyText = #party.names > 0 and "Turn on who to read (sets Read to Picked members)." or (party.modApi and "Your party shows here. Turn on who to read." or "Install the Hypixel Mod API plugin to pick from your party here. Or /ptts pick <name>.")
    local sig = setupStatus() .. "|" .. partyText .. "|" .. table.concat(party.names, ",")
    if sig == shownSchema then syncMembers() return end
    shownSchema = sig
    pcall(starfish.schema.clear)
    starfish.schema.section({
        key = "setup",
        label = "Party TTS",
        description = setupStatus(),
        settings = {
            { key = "send", type = "toggle", default = true, label = "Send Party Chat", description = "Posts party chat to your Discord channel." },
            { key = "webhook", type = "text", default = "", label = "Discord Webhook", description = "The channel's webhook link. Keep it private." },
            { key = "read", type = "cycle", default = EVERYONE, label = "Read", description = "Whose lines are sent.", values = {
                { text = "Picked members", value = PICKED },
                { text = "Everyone but me", value = ALL_BUT_ME },
                { text = "Everyone", value = EVERYONE },
            } },
            { key = "picked", type = "text", default = "", label = "Picked Members", description = "Names, comma separated." },
        },
    })
    starfish.schema.section({
        key = "party",
        label = "Your Party",
        description = partyText,
        settings = memberSettings,
    })
    starfish.schema.section({
        key = "options",
        label = "Options",
        settings = {
            { key = "mine", type = "toggle", default = false, label = "My Own Lines", description = "With Picked members, sends yours too." },
            { key = "names", type = "toggle", default = true, label = "Show Names", description = "Posts each line as the one who typed it." },
            { key = "words", type = "text", default = DEFAULT_WORDS, label = "Word List", description = "Words to say differently, like gg=good game." },
            { key = "guild", type = "toggle", default = false, label = "Guild Chat", description = "Sends guild chat too." },
            { key = "toggleKey", type = "cycle", default = "none", label = "Toggle Key", description = "Turns sending on and off.", values = keyValues() },
            { key = "setupHelp", type = "button", text = "Show", label = "Setup Steps", description = "Shows the setup steps in chat." },
        },
    })
    syncMembers()
end

-- Who's in the party (Hypixel Mod API, no chat command)

local nameOf = {}   -- uuid (no dashes, lower) -> name

local function normUuid(u)
    if type(u) ~= "string" then return nil end
    local s = lower(u:gsub("-", ""))
    return #s == 32 and s or nil
end

local function myName()
    local me = starfish.players.me()
    return me and me.name or nil
end

local function isMe(name)
    local me = myName()
    return me ~= nil and lower(me) == lower(name)
end

local showPartyInChat

local function askParty(inMs)
    local at = now() + inMs
    if not party.askAt or at < party.askAt then party.askAt = at end
end

local function showMembers(ids)
    local names = {}
    for _, id in ipairs(ids) do
        if nameOf[id] then names[#names + 1] = nameOf[id] end
    end
    table.sort(names, function(a, b) return lower(a) < lower(b) end)
    -- members who left: their switch is cleared so old names don't pile up in the config
    local still = {}
    for _, n in ipairs(names) do still[lower(n)] = true end
    for _, n in ipairs(party.names) do
        if not still[lower(n)] then pcall(starfish.config.set, memberKey(n), nil) end
    end
    party.names = names
    declareSchema()
    if party.showInChat then
        party.showInChat = false
        showPartyInChat()
    end
end

local function partyTick()
    if not party.askAt or now() < party.askAt or now() - party.askedAt < PARTY_GAP_MS then return end
    party.askAt = nil
    party.askedAt = now()
    local ok = pcall(function() starfish.plugins.require("hypixel-mod-api").requestPartyInfo() end)
    if party.modApi ~= ok then
        party.modApi = ok
        declareSchema()
    end
    if not ok and party.showInChat then
        party.showInChat = false
        warn("Needs the Hypixel Mod API plugin. Or /ptts pick <name>.")
    end
end

starfish.events.on("hypixel:party_info", function(result)
    if not result or not result.success then return end
    local ids, myId = {}, nil
    local me = starfish.players.me()
    if me then myId = normUuid(me.uuid) end
    party.inParty = result.inParty == true
    if result.inParty then
        for _, m in ipairs(result.members or {}) do
            local id = normUuid(m.uuid)
            if id and id ~= myId then ids[#ids + 1] = id end
        end
    end
    for _, p in ipairs(starfish.players.all()) do
        local id = normUuid(p.uuid)
        if id and p.name then nameOf[id] = nameOf[id] or p.name end
    end
    showMembers(ids)
    for _, id in ipairs(ids) do
        if not nameOf[id] then
            starfish.http.get("https://sessionserver.mojang.com/session/minecraft/profile/" .. id, function(r)
                local n = r and r.data and r.data.name
                if type(n) == "string" and n:match("^[%w_]+$") then
                    nameOf[id] = n
                    showMembers(ids)
                end
            end)
        end
    end
end)

pcall(function()
    starfish.events.on("hypixel:location", function() askParty(1500) end)
end)

-- Posting

local stats = { posted = 0, lastError = nil, broken = false, inFlight = false, inFlightAt = 0 }

local function problem()
    if not L.webhook(cfg("webhook")) then
        if trim(cfg("webhook") or "") ~= "" then return "That webhook link is cut off or wrong. Paste it again into Discord Webhook on Party TTS's page in the Starfish app." end
        return "No webhook yet. Paste its link into Discord Webhook on Party TTS's page in the Starfish app. Steps: /ptts setup"
    end
    if stats.broken then return "Discord doesn't know this webhook. Paste a new link, then /ptts test" end
    return nil
end

local function retryAfter(r)
    local v = r.data and type(r.data) == "table" and tonumber(r.data.retry_after)
    if not v and r.body then v = tonumber(r.body:match('"retry_after"%s*:%s*([%d%.]+)')) end
    return v and math.floor(v * 1000) or 1000
end

local function ok(r) return r and r.status and r.status >= 200 and r.status < 300 end

local function postTo(url, body, callback)
    starfish.http.request({
        url = url,
        method = "POST",
        headers = { ["Content-Type"] = "application/json" },
        body = body,
    }, callback)
end

local function pump()
    if not cfg("send") or stats.broken then O.clear() return end
    if stats.inFlight then
        -- a request that never came back doesn't block posting for ever
        if now() - stats.inFlightAt < POST_TIMEOUT_MS then return end
        stats.inFlight = false
        stats.lastError = "timed out"
    end
    local url = L.webhook(cfg("webhook"))
    if not url then return end
    local p = O.next(now())
    if not p then return end
    stats.inFlight, stats.inFlightAt = true, now()
    local token = stats.inFlightAt
    postTo(url, L.post(p.name, p.words), function(r)
        if stats.inFlightAt ~= token then return end   -- timed out already
        stats.inFlight = false
        if ok(r) then
            stats.posted = stats.posted + 1
            stats.lastError = nil
        elseif r and r.status == 429 then
            O.retry(p, retryAfter(r), now())
        elseif r and (r.status == 401 or r.status == 404) then
            stats.lastError = "Discord said " .. r.status .. " (is the webhook deleted?)"
            starfish.log.warn("posting failed: " .. stats.lastError)
            stats.broken = true
            O.clear()
            warn("Stopped: Discord doesn't know this webhook. Paste a new link, then /ptts test")
        else
            stats.lastError = (r and r.status) and ("Discord said " .. r.status) or ((r and r.error) or "no answer")
            starfish.log.warn("posting failed: " .. stats.lastError)
        end
    end)
end

starfish.timers.interval(100, pump)
starfish.timers.interval(500, partyTick)

-- Party chat

local function wanted(name)
    local mode = cfg("read")
    if isMe(name) then return mode == EVERYONE or (mode == PICKED and cfg("mine") == true) end
    if mode == EVERYONE or mode == ALL_BUT_ME then return true end
    return isPicked(name)
end

local function partyChanged(text)
    for _, s in ipairs(PARTY_CHANGED) do
        if text:find(s, 1, true) then return true end
    end
    return false
end

starfish.chat.onReceive(function(msg)
    if msg.kind == "actionBar" then return end
    local line = msg.legacy or ""
    if partyChanged(strip(line)) then askParty(800) end
    if not cfg("send") or stats.broken or not L.webhook(cfg("webhook")) then return end
    local name, words = L.parse(line, cfg("guild") == true)
    if not name or not wanted(name) then return end
    local text = L.clean(words, L.wordList(cfg("words")))
    if not text then return end
    O.add(cfg("names") ~= false and name or nil, text, now())   -- false: a repeat, skipped
end)

-- Commands

local SETUP_LINES = {
    "§8 1. §7Discord: make a text channel, like §f#party-tts",
    "§8 2. §7Channel settings §8> §7Integrations §8> §7Webhooks §8> §7New Webhook §8> §7Copy Webhook URL",
    "§8 3. §7Starfish app §8> §7Party TTS §8> §7paste it into §fDiscord Webhook",
    "§8 4. §7Add TTS Bot (tts.bot), then in Discord: §f/setup #party-tts§7 and §f/set botignore§7 off",
    "§8 5. §7Optional: read only some friends with §f/ptts pick",
    "§8 6. §7Join the call, §f/join§7 in Discord, then §f/ptts test",
    "§8 7. §7It's on by default. §f/ptts§7 turns it off and on",
}

local function showSetup()
    say("§fSetup")
    for _, l in ipairs(SETUP_LINES) do starfish.chat.sendToClient(l) end
    starfish.chat.sendToClient("§8 Only one person in the party should send. Tell your party.")
end

local function readingText()
    local mode = cfg("read")
    if mode == EVERYONE then return "everyone" end
    if mode == ALL_BUT_ME then return "everyone but you" end
    local p = pickedList()
    if #p == 0 then return cfg("mine") and "you" or "nobody §7(§f/ptts pick§7)" end
    return table.concat(p, ", ") .. (cfg("mine") and " and you" or "")
end

local function toggle()
    local on = not cfg("send")
    starfish.config.set("send", on)
    if on then stats.broken = false end
    if on then say("§aOn §8· §7reading §f" .. readingText()) else say("§cOff") end
    if not on then return end
    local pr = problem()
    if pr then warn(pr)
    elseif cfg("read") == PICKED and #pickedList() == 0 and not cfg("mine") then warn("Nobody's picked yet. /ptts pick") end
end

local function pick(name, on)
    local list, had = {}, false
    for _, n in ipairs(pickedList()) do
        if lower(n) == lower(name) then had = true else list[#list + 1] = n end
    end
    if on then list[#list + 1] = name end
    setPicked(list)
    if on then
        say("§7Reading §f" .. name)
        if isMe(name) and not cfg("mine") then warn("That's you. Turn on My Own Lines too.") end
        if cfg("read") ~= PICKED then
            starfish.config.set("read", PICKED)
            say("§7Read set to §fPicked members")
        end
        if not cfg("send") then say("§7Sending is off. §f/ptts§7 turns it on.") end
    else
        say(had and ("§7Not reading §f" .. name .. "§7 any more") or ("§f" .. name .. "§7 wasn't picked"))
    end
end

showPartyInChat = function()
    if #party.names == 0 then
        say(party.inParty and "§7Couldn't get your party's names yet. Try again in a moment." or "§7You're not in a party.")
        return
    end
    local parts = { starfish.text.of("§7Click who to read:") }
    for _, n in ipairs(party.names) do
        local on = isPicked(n)
        parts[#parts + 1] = starfish.text.of(on and ("§a✔ " .. n) or ("§8[§f" .. n .. "§8]"))
            :run(on and ("/ptts unpick " .. n) or ("/ptts pick " .. n))
            :hover(on and ("§7Click to stop reading §f" .. n) or ("§7Click to read §f" .. n))
    end
    say(starfish.text.join(parts, " "))
end

local function test()
    local url = L.webhook(cfg("webhook"))
    if not url then warn(problem()) return end
    postTo(url, L.post(nil, "Party chat test"), function(r)
        if ok(r) then
            stats.broken = false
            starfish.chat.success("Test sent. TTS Bot should say \"Party chat test\".")
        elseif r and (r.status == 401 or r.status == 404) then
            starfish.chat.error("Test failed: Discord doesn't know this webhook. Copy the link again.")
        else
            starfish.chat.error("Test failed: " .. ((r and r.status) and ("Discord said " .. r.status) or ((r and r.error) or "no answer")))
        end
    end)
end

local function status()
    local line = (cfg("send") and "§aOn" or "§cOff") .. " §8· §7reading §f" .. readingText() .. " §8· §f" .. stats.posted .. " §7sent"
    if O.dropped > 0 then line = line .. " §8· §f" .. O.dropped .. " §7too late" end
    say(line)
    local pr = problem()
    if pr then warn(pr) elseif stats.lastError then say("§7Last error: §c" .. stats.lastError) end
end

starfish.commands.register("toggle", {
    description = "Turns sending on or off",
    default = true,
    arguments = {
        { name = "first", type = "string", optional = true },
    },
}, function(ctx)
    local first = ctx.args.first
    if first == nil or first == "" then toggle() return end
    return "§7Usage: §f/ptts §8[§fpick§8|§funpick§8|§ftest§8|§fstatus§8|§fsetup§8]"
end)

starfish.commands.register("pick", {
    description = "Reads this player's lines (no name: click your party members)",
    arguments = { { name = "name", type = "string", optional = true } },
}, function(ctx)
    if not ctx.args.name or ctx.args.name == "" then
        party.showInChat = true
        party.askedAt = -PARTY_GAP_MS
        askParty(0)
        partyTick()
        return
    end
    if not ctx.args.name:match("^[%w_]+$") or #ctx.args.name > 16 then return "§cNot a player name" end
    pick(ctx.args.name, true)
end)

starfish.commands.register("unpick", {
    description = "Stops reading this player's lines",
    arguments = { { name = "name", type = "string" } },
}, function(ctx) pick(ctx.args.name, false) end)

starfish.commands.register("test", { description = "Posts a test line" }, function() test() end)
starfish.commands.register("status", { description = "Shows if it's on, who is read and the last error" }, function() status() end)
starfish.commands.register("setup", { description = "Shows the setup steps" }, function() showSetup() end)

starfish.commands.registerGlobal("pcd", { description = "Party TTS on or off" }, function() toggle() end)

-- Config changes

local binding = nil
local function bindKey()
    if binding then pcall(starfish.input.unbind, binding) binding = nil end
    local k = cfg("toggleKey")
    if k and k ~= "none" then
        local okBind = pcall(starfish.input.bind, k, { onPress = toggle, passThrough = true })
        if okBind then binding = k end
    end
end

starfish.config.onChangeAny(function(_, key, value)
    if key == "setupHelp" then showSetup() return end
    if key == "toggleKey" then bindKey() return end
    if key == "webhook" then
        stats.broken = false
        local url = L.webhook(value)
        if url and url ~= value then starfish.config.set("webhook", url) return end
    end
    if key == "send" and value then stats.broken = false end
    if type(key) == "string" and key:sub(1, 7) == "member." then
        for _, n in ipairs(party.names) do
            if memberKey(n) == key and isPicked(n) ~= (value == true) then pick(n, value == true) end
        end
        return
    end
    declareSchema()
end)

-- Startup

declareSchema()
bindKey()
askParty(0)
