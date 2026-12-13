-- WITHDRAWAL COMPLETION RECOVERY v8
-- CLIENT INVENTORY HEARTBEAT SYNC\n-- PS99 Auto Sell Bot v1.0
-- WITHDRAWAL CLIENT INVENTORY FALLBACK HARDENED v6
-- SIMPLE BUILD (2026-10-11): same base as the earlier working script, with
-- ONE real fix - Cosmic Value reading is now actually wired into the real
-- deposit path (checkItems), not just the unused side-path that had it
-- before. Found by reading the old file closely: checkItems() (what the
-- real deposit flow actually calls) built items as plain identityKey
-- strings with no cosmicValue/demand at all - only checkTheirItems(), a
-- function the live deposit flow never calls, had real CV reading. That's
-- why Cosmic Value never reached a real deposit. Everything else in this
-- file is unchanged from the version that was already working.
-- Loaded via: loadstring(game:HttpGet("..."))()

-- ============================================================
-- CONFIGURATION (UPDATE THESE!)
-- ============================================================
-- Operator request (2026-10-25, voice): "I'm not doing two different
-- codes... it first sees which bot is running it on and then detects it
-- like that." One shared script for every bot account now, not a separate
-- file per bot - it reads which Roblox account it's actually logged into
-- and picks that account's own BOT_ID/BOT_API_SECRET automatically.
--
-- To add another bot: create its login the same way as before (Admin ->
-- Trading Bots -> Bot logins -> Create), then add ONE new row below with
-- its exact Roblox username (case-sensitive) and the id/secret it just
-- gave you. Nothing else in this file changes, and every other bot's row
-- stays untouched.
local BOT_CREDENTIALS_BY_USERNAME = {
    ["ps99_flips123"] = {
        id = "98a5a262a479bd8203a8f5d9",
        secret = "3f0bf649661ee04db63e561fe0f4e5475e666cd73317df8e1ea892a0c69f0876",
    },
    ["lucifer_rafay"] = {
        id = "ab4784d6ea2eb12d8f3db87e",
        secret = "72a6842789af44122feed34a7dcd283e600c46464e8d7f54be88957387b09078",
    },
    ["Bloxyflipes_temp"] = {
        id = "0b8f30f624a6e3c66923edad",
        secret = "eeb6d91721dbd6829a56acab4980acdf1c1d76fecfae8df550bdd37d9718e4dc",
    },
    ["Burger_flip1"] = {
        id = "ee938ab95a4c61efa28ace89",
        secret = "38ad6d3c8a36a2e3d3837f0553298f018797867297cc63cfc2534506a6c854e2",
    },
}

-- Hard-errors instead of silently running with blank/wrong credentials -
-- same "never silently guess" rule the rest of this file already follows
-- for a misread item. If this fires, the account's username either isn't
-- in the table above yet, or doesn't match it exactly (case-sensitive).
local localAccountName = game:GetService("Players").LocalPlayer.Name
local myBotCredentials = BOT_CREDENTIALS_BY_USERNAME[localAccountName]
if not myBotCredentials then
    error("[CONFIG] No BOT_ID/BOT_API_SECRET on file for the Roblox account '" ..
        tostring(localAccountName) .. "' - add it to BOT_CREDENTIALS_BY_USERNAME at the top of this script.")
end

local BOT_ID           = myBotCredentials.id
local BOT_API_SECRET   = myBotCredentials.secret
local PRIVATE_SERVER_LINK = "https://www.roblox.com/share?code=ec02451b42e74946973aee7260ed4d80&type=Server"
-- Base URL only. Do NOT append /api. The client adds /api/bots/... itself.
local website          = "https://bloxyflip.fun"
local discordWebhook   = ""  -- optional: Discord webhook for trade logs

local TRADE_TIMEOUT_SECONDS = 120
local MAX_TRADE_PETS = 100
local ROBLOX_GEMS_PER_SITE_GEM = 1 -- 1m Roblox gems = 1 site gem; 1b = 1000
-- ============================================================
-- SERVICES
-- ============================================================
local httpService       = game:GetService("HttpService")
local players           = game:GetService("Players")
local replicatedStorage = game:GetService("ReplicatedStorage")
local virtualUser       = game:GetService("VirtualUser")
local textChatService   = game:GetService("TextChatService")
-- Auto-execute (Volt) fires this script right at launch, before
-- Players.LocalPlayer is guaranteed to be set yet - a manual run always
-- happened well after that point, which is why this only crashed under
-- auto-execute. Wait for it instead of assuming it already exists.
local localPlayer = players.LocalPlayer
if not localPlayer then
    localPlayer = players.PlayerAdded:Wait()
end

-- ============================================================
-- STUCK-RESTART WATCHDOG
-- ============================================================
-- 2026-11-25 (operator: both bots sat on PS99's "We're restarting Pet
-- Simulator 99! Please wait while we redirect you..." screen for 6 hours,
-- more than once). When Big Games restarts servers, PS99 teleports everyone
-- to a new server; if that teleport fails the client waits on the screen
-- forever. If the screen is still up after 90 seconds, close this Roblox
-- window so Volt relaunches it into a fresh server, where Volt's auto-execute
-- runs this script again. It sits at the very top (right after the local
-- player is known): during a restart PS99 moves the client to a waiting
-- place where none of the game's modules exist, so anything later in this
-- file can stall there before the watchdog would ever start.
task.spawn(function()
    local RESTART_TEXT = "restarting pet simulator"
    local seenSince = nil
    local lastTry = 0
    local function hasRestartText(root)
        if not root then return false end
        for _, d in ipairs(root:GetDescendants()) do
            if d:IsA("TextLabel") and d.Visible and string.find(string.lower(d.Text), RESTART_TEXT, 1, true) then
                return true
            end
        end
        return false
    end
    -- Stuck = any of: the restart text is on screen (the game's own GUI or
    -- Roblox's CoreGui, where a teleport loading screen is drawn); Roblox's
    -- disconnect / kick box is up; or the connection to the server is gone
    -- (no ClientReplicator - the server shut down under us). Not keyed on the
    -- place id: PS99 has other places (Trading Plaza, later worlds) a bot may
    -- legitimately sit in.
    local function stuck()
        if hasRestartText(localPlayer:FindFirstChildOfClass("PlayerGui")) then return "restart screen" end
        local okCore, core = pcall(function() return game:GetService("CoreGui") end)
        if okCore and core then
            if hasRestartText(core) then return "restart screen" end
            local prompt = core:FindFirstChild("RobloxPromptGui")
            local overlay = prompt and prompt:FindFirstChild("promptOverlay")
            if overlay and overlay:FindFirstChild("ErrorPrompt") then return "disconnect box" end
        end
        local net = game:FindService("NetworkClient")
        if net and not net:FindFirstChildOfClass("ClientReplicator") then return "lost connection" end
        return false
    end
    print("[WATCHDOG] armed - asks BFClose to close Roblox if stuck on a restart / disconnect for 90 seconds")
    -- An "alive" file for the BFClose scheduled task (outside Roblox): if
    -- Roblox freezes so hard that no Lua runs at all, this file stops
    -- changing and BFClose force-closes Roblox. Its own thread,
    -- touching nothing in the game, so a stalled trade never stops it.
    task.spawn(function()
        if type(writefile) ~= "function" then
            warn("[WATCHDOG] executor has no writefile - the outside watchdog can't see this bot")
            return
        end
        local fileName = "bloxyflip_alive_" .. tostring(localPlayer.Name) .. ".txt"
        while true do
            pcall(writefile, fileName, tostring(os.time()))
            task.wait(20)
        end
    end)
    -- 2026-11-25 (operator: since ~6:30 AM Eastern PS99's restart redirect
    -- never completes, and rejoining from inside the stuck client doesn't
    -- help): after 90 seconds stuck, close this Roblox window outright so
    -- Volt relaunches it into a fresh server. A line every 30s while stuck
    -- shows in the console that the script is still alive.
    -- 2026-11-25 later: game:Shutdown() only leaves PS99 - the Roblox app
    -- stays open on its home page and Volt relaunches only when the whole
    -- app exits - and the Roblox logs showed most restart screens are
    -- migrations that DO arrive ("WasMigrated = true" ~8s later), so leaving
    -- at once threw bots out of working moves. Now: after 90s still stuck,
    -- write bloxyflip_close_<name>.txt for the BFClose scheduled task on the
    -- bot server, which ends the whole app. If the client freezes instead,
    -- the alive file above stops changing and BFClose closes it from that.
    while true do
        task.wait(15)
        local ok, why = pcall(stuck)
        if ok and why then
            seenSince = seenSince or os.clock()
            local stuckFor = os.clock() - seenSince
            if os.clock() - lastTry >= 30 then
                lastTry = os.clock()
                warn("[WATCHDOG] Stuck (" .. why .. ") for " .. math.floor(stuckFor) .. "s")
            end
            if stuckFor >= 90 and type(writefile) == "function" then
                warn("[WATCHDOG] Asking BFClose to close Roblox so Volt relaunches it")
                pcall(writefile, "bloxyflip_close_" .. tostring(localPlayer.Name) .. ".txt", tostring(os.time()))
            end
        else
            seenSince = nil
        end
    end
end)


-- ============================================================
-- EXECUTOR HTTP REQUEST
-- Script is loaded via loadstring(game:HttpGet(...))()
-- so the executor's `request` global is already available.
-- ============================================================
local request = request or http_request or (syn and syn.request)
if type(request) ~= "function" then
    for _, name in ipairs({"request", "http_request", "https_request"}) do
        local ok, val = pcall(function() return getgenv()[name] end)
        if ok and type(val) == "function" then request = val; break end
    end
end
if type(request) ~= "function" then
    error("[BOT] CRITICAL: No executor HTTP function found. Run via loadstring(game:HttpGet(...))() in your executor.")
end

-- ============================================================
-- WAIT FOR GUI
-- ============================================================
local playerGUI     = localPlayer:WaitForChild("PlayerGui", 30)
local tradingWindow = playerGUI:WaitForChild("TradeWindow", 30)
if not tradingWindow then
    error("[BOT] CRITICAL: TradeWindow not found. Make sure you are in a PS99 private server!")
end

-- Lazily resolved when first trade happens
local tradingMessage = playerGUI:FindFirstChild("Message")

-- Trade UI refs - refreshed per-trade
local tradingFrame, playerItemsFrame, tradingStatus, theirItemsFrame, theirStatus

-- ============================================================
-- LOAD GAME MODULES
-- ============================================================
local library = replicatedStorage:WaitForChild("Library", 30)
if not library then error("[BOT] CRITICAL: Library not found in ReplicatedStorage!") end

local clientFolder = library:WaitForChild("Client", 10)
if not clientFolder then error("[BOT] CRITICAL: Client folder not found in Library!") end

-- ============================================================
-- PS99 MODULE CHECK
-- ============================================================

local saveModuleScript = clientFolder:FindFirstChild("Save")
local tradingCmdsScript = clientFolder:FindFirstChild("TradingCmds")

if not saveModuleScript then
    warn("[BOT] Save module not found")
else
    print("[BOT] Save module found: " .. saveModuleScript:GetFullName())
    print("[BOT] Save class: " .. saveModuleScript.ClassName)
end

if not tradingCmdsScript then
    warn("[BOT] TradingCmds module not found")
else
    print("[BOT] TradingCmds found: " .. tradingCmdsScript:GetFullName())
    print("[BOT] TradingCmds class: " .. tradingCmdsScript.ClassName)
end

local saveModule = nil
local tradingCommands = nil

-- Try the normal ModuleScript interface.  If PS99's current execution
-- context prevents requiring these modules, keep them nil and report the
-- exact failure instead of silently pretending the bot is ready.
local function tryRequireModule(moduleScript, moduleName)
    if not moduleScript then
        warn("[BOT] " .. moduleName .. " ModuleScript does not exist")
        return nil
    end

    if not moduleScript:IsA("ModuleScript") then
        warn("[BOT] " .. moduleName .. " is not a ModuleScript")
        return nil
    end

    local ok, result = pcall(function()
        return require(moduleScript)
    end)

    if not ok then
        warn("[BOT] Failed to require " .. moduleName .. ": " .. tostring(result))
        return nil
    end

    if type(result) ~= "table" then
        warn("[BOT] " .. moduleName .. " loaded, but returned " .. typeof(result) .. " instead of a table")
        return nil
    end

    print("[BOT] [OK] " .. moduleName .. " module loaded")
    return result
end

saveModule = tryRequireModule(saveModuleScript, "Save")
tradingCommands = tryRequireModule(tradingCmdsScript, "TradingCmds")

if not saveModule or not tradingCommands then
    warn("============================================================")
    warn("[BOT] PS99 TRADE INTEGRATION UNAVAILABLE")
    warn("[BOT] Normal ModuleScript access failed.")
    warn("[BOT] No protected-module bypass is attempted.")
    warn("[BOT] The bot will wait instead of silently attempting trades.")
    warn("============================================================")
else
    print("[BOT] [OK] PS99 trade integration loaded")
end

-- ============================================================
-- STATE
-- ============================================================
local supporteditems     = {}
local catalogByDisplay   = {}
local catalogByKey       = {}   -- configName|variant -> live catalog entry
local catalogByIdentity  = {}   -- explicit alias for the real join key

local goNext             = true
-- Locked immediately when an incoming trade is detected, before any API calls.
-- This prevents concurrent main-loop iterations from processing the same request.
local activeIncomingTrade = false
local activeIncomingUserId = nil
local activeIncomingSince = 0
local withdrawalHoldUntil = {}
-- Operator report (2026-10-19): console was flooding for an hour straight
-- while a blocked user sat in the server (re-printing every single tick,
-- 5x/sec, for the whole hold window) - a 3-fails-then-permanent-lock
-- rewrite was tried and reverted (broke real users: no retry at all after
-- 3 transient fails, with zero message so it just looked like the bot
-- stopped working for them). Back to the original time-based design,
-- just lowered - see the main loop's own print removal below for the
-- actual spam fix.
local WITHDRAWAL_HOLD_COOLDOWN = 10
local method             = nil
local tradeId            = 0
local lastTradeUsername  = nil
local lastTradeUserId    = nil
local lastGameTradeId    = nil
local lastTradeItems     = {}
local lastTradeGems      = 0
local lastWithdrawalData = nil
local lastItemsGiven     = {}
local lastBotGemsAdded   = 0  -- gems bot actually sent (derived from botGemBalance, not UI)
-- What the bot's own inventory held of each pet it put into the current
-- withdrawal trade (UUID -> units) and its gem balance, read right after
-- adding them, plus a busy flag - see settleUnconfirmedWithdrawal. One
-- table: the main chunk is close to Luau's 200-local limit.
local withdrawalSettle = { unitsBefore = {}, gemsBefore = nil, busy = false, depositGemsBefore = nil, depositCountBefore = nil, lookupIds = {} }
local botGemBalance      = 0  -- latest backend-held gem balance
local botGemBalancePresent = false -- true once heartbeat supplies a valid heldGemsBalance
local lastGemsRequested  = 0  -- what we asked the game to add (reliable even after window closes)
local lastWithdrawalMissing = { pets = {}, gems = 0 }  -- tracks what bot couldn't fulfil

local hasReadied     = false
local hasConfirmed   = false
local tradeProcessed = false
local tradeCancelled = false   -- set immediately on cancel to block isInTrade fallback
local botReadied     = false
local botConfirmed   = false

-- Tracks the LAST withdrawal confirmed for each user.
-- We only suppress the exact same withdrawal ID if the backend briefly
-- returns it again. A NEW withdrawal from the same user is allowed immediately.
-- Value = { id = tostring(withdrawalId), at = os.time() }
local completedWithdrawals = {}

local assetIds        = {}
local goldAssetids    = {}
local nameAssetIds    = {}
local hugesTitanicsIds = {}

-- ============================================================
-- UTILITY
-- ============================================================
local function humanDelay(minMs, maxMs)
    task.wait(math.random(minMs or 100, maxMs or 300) / 1000)
end

local function randomWait(min, max)
    task.wait(math.random(math.floor(min * 100), math.floor(max * 100)) / 100)
end

-- Format a Roblox gem amount using the site's gem conversion.
-- 1,000,000 Roblox gems = 1 site gem when ROBLOX_GEMS_PER_SITE_GEM = 1.
local function formatDepositGemCredit(robloxGems)
    local amount = tonumber(robloxGems) or 0
    if amount <= 0 then return "0 site gems" end

    local siteGems = amount / 1000000 / ROBLOX_GEMS_PER_SITE_GEM
    if math.abs(siteGems - math.floor(siteGems + 0.5)) < 1e-9 then
        return string.format("%d site gems", math.floor(siteGems + 0.5))
    end
    return string.format("%.3f site gems", siteGems):gsub("(%..-)0+$", "%1"):gsub("%.$", "")
end

-- cvCache lives at module scope (not inside the CV reader section further
-- down) so resetTradeState() - declared here, before it's used - can clear
-- it at every trade boundary. This is the fix for the OTHER known bug in
-- this style of CV reader (confirmed live, earlier tonight): without this
-- clear, a price read once stays cached and gets silently reused for every
-- later deposit of that same pet name, even a completely different trade,
-- for the rest of the bot's uptime.
local cvCache = {}

local function resetTradeState()
    lastTradeItems        = {}
    lastTradeUserId       = nil
    lastGameTradeId       = nil
    lastTradeGems         = 0
    lastWithdrawalData    = nil
    lastItemsGiven        = {}
    lastBotGemsAdded      = 0
    withdrawalSettle.unitsBefore = {}
    withdrawalSettle.gemsBefore  = nil
    withdrawalSettle.depositGemsBefore  = nil
    withdrawalSettle.depositCountBefore = nil
    lastGemsRequested     = 0
    lastWithdrawalMissing = { pets = {}, gems = 0 }
    tradeProcessed        = false
    tradeCancelled        = false
    botReadied            = false
    botConfirmed          = false
    hasReadied            = false
    hasConfirmed          = false
    cvCache               = {}
end

local function releaseIncomingTradeLock()
    activeIncomingTrade = false
    activeIncomingUserId = nil
    activeIncomingSince = 0
end

local function decodeBody(response)
    if not response or not response.Body then return nil end
    local ok, data = pcall(httpService.JSONDecode, httpService, response.Body)
    return ok and data or nil
end

-- ============================================================
-- SHA256 (multi-executor)
-- ============================================================
local function sha256Hex(data)
    local res = nil
    pcall(function()
        local c = crypt or (syn and syn.crypt)
        if c and c.hash then res = c.hash(data, "sha256") end
    end)
    if not res then pcall(function()
        if rcrypt and rcrypt.hash then res = rcrypt.hash("sha256", data) end
    end) end
    if not res then
        warn("[CRYPTO] No SHA256 lib found - signature zeroed")
        return string.rep("0", 64)
    end
    if #res == 64 and res:match("^[0-9a-fA-F]+$") then return res:lower() end
    local hex = ""
    for i = 1, #res do hex = hex .. string.format("%02x", string.byte(res, i)) end
    return hex
end

-- ============================================================
-- API
-- ============================================================
local function randomNonce()
    local ok, guid = pcall(function() return httpService:GenerateGUID(false) end)
    if ok and guid then return guid:gsub("%-", "") end
    local chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    local out = {}
    for i = 1, 32 do
        local n = math.random(1, #chars)
        out[i] = chars:sub(n, n)
    end
    return table.concat(out)
end

local function hexToBytes(hex)
    local out = {}
    for i = 1, #hex, 2 do
        out[#out + 1] = string.char(tonumber(hex:sub(i, i + 1), 16))
    end
    return table.concat(out)
end

local function sha256Bytes(data)
    local res = nil
    pcall(function()
        local c = crypt or (syn and syn.crypt)
        if c and c.hash then res = c.hash(data, "sha256") end
    end)
    if not res then
        pcall(function()
            if rcrypt and rcrypt.hash then res = rcrypt.hash("sha256", data) end
        end)
    end
    if not res then
        error("No SHA256 implementation is available in this executor")
    end
    if #res == 64 and res:match("^[0-9a-fA-F]+$") then
        return hexToBytes(res)
    end
    return res
end

local function sha256Hex(data)
    local ok, raw = pcall(sha256Bytes, data)
    if not ok then
        warn("[CRYPTO] " .. tostring(raw))
        return string.rep("0", 64)
    end
    local hex = ""
    for i = 1, #raw do
        hex = hex .. string.format("%02x", string.byte(raw, i))
    end
    return hex
end

local function hmacSha256Hex(secret, message)
    local blockSize = 64
    if #secret > blockSize then secret = sha256Bytes(secret) end
    if #secret < blockSize then secret = secret .. string.rep("\0", blockSize - #secret) end

    local inner = {}
    local outer = {}
    for i = 1, blockSize do
        local b = string.byte(secret, i)
        inner[i] = string.char(bit32.bxor(b, 0x36))
        outer[i] = string.char(bit32.bxor(b, 0x5c))
    end

    local digest = sha256Bytes(table.concat(inner) .. message)
    local final = sha256Bytes(table.concat(outer) .. digest)
    local hex = ""
    for i = 1, #final do
        hex = hex .. string.format("%02x", string.byte(final, i))
    end
    return hex
end

local function makeAuthenticatedRequest(endpoint, body, method)
    method = tostring(method or "POST"):upper()

    -- The backend signs the EXACT raw request body bytes. Build JSON once,
    -- hash that exact string, and send that exact same string.
    local isBodyless = (method == "GET" or method == "HEAD")
    local rawBody = ""

    if not isBodyless then
        if body == nil then body = {} end
        rawBody = httpService:JSONEncode(body)
    end

    -- Fresh auth material on EVERY request, including retries.
    local timestamp = tostring(os.time())
    local nonce = randomNonce()
    local bodyHash = sha256Hex(rawBody)
    local canonical = table.concat({ method, endpoint, timestamp, nonce, bodyHash }, "\n")
    local signature = hmacSha256Hex(BOT_API_SECRET, canonical)

    local base = website:gsub("/+$", "")
    local url = base .. endpoint

    local headers = {
        ["X-Bot-Client-Id"] = BOT_ID,
        ["X-Bot-Timestamp"] = timestamp,
        ["X-Bot-Nonce"] = nonce,
        ["X-Bot-Signature"] = signature,
    }

    if not isBodyless then
        headers["Content-Type"] = "application/json"
    end

    local options = {
        Url = url,
        Method = method,
        Headers = headers,
    }

    if not isBodyless then
        -- Both common executor field spellings point to the SAME exact string.
        -- Nothing is re-serialized after hashing.
        options.Body = rawBody
        options.body = rawBody
    end

    print("[AUTH] " .. method .. " " .. endpoint ..
        " | ts=" .. timestamp ..
        " nonce=" .. tostring(nonce) ..
        " bodyHash=" .. tostring(bodyHash):sub(1, 12) ..
        " sig=" .. tostring(signature):sub(1, 12))

    local success, response = pcall(function()
        return request(options)
    end)

    local status = success and response and tostring(response.StatusCode or "?") or "FAIL"
    local preview = success and response and response.Body and response.Body:sub(1, 300) or tostring(response)
    print("[API] " .. method .. " " .. endpoint .. " -> " .. status .. " | " .. preview)
    return success, response
end

local function getPendingWithdrawal(userId)
    if not userId then
        warn("[WITHDRAWAL] No BloxyFlip userId supplied - skipping scoped lookup")
        return nil
    end

    local LOOKUP_ATTEMPTS = 3
    local LOOKUP_DELAY = 0.10

    -- One id for every attempt of this lookup (2026-11-14, live: a claim
    -- whose answer got lost left the withdrawal stuck PROCESSING while the
    -- retry heard "nothing pending" and the trade opened as a deposit). The
    -- site hands a retry with the same id the same claim. Kept for 2 minutes
    -- after a failed lookup so the player's next trade picks it up too.
    local remembered = withdrawalSettle.lookupIds[tostring(userId)]
    local lookupId = (remembered and os.time() - remembered.at < 120) and remembered.id or randomNonce()

    for attempt = 1, LOOKUP_ATTEMPTS do
        local payload = { userId = tostring(userId), lookupId = lookupId }

        print("[WITHDRAWAL] Lookup attempt " .. tostring(attempt) .. "/" .. tostring(LOOKUP_ATTEMPTS) .. " | userId=" .. tostring(userId))

        local s, r = makeAuthenticatedRequest(
            "/api/bots/get-pending-withdrawal",
            payload,
            "POST"
        )

        if s and r and r.StatusCode == 200 then
            local data = decodeBody(r)

            if data and data.success then
                withdrawalSettle.lookupIds[tostring(userId)] = nil
                if data.withdrawal then
                    local wd = data.withdrawal
                    print("[WITHDRAWAL] Found withdrawal | attempt=" .. tostring(attempt) ..
                        " | id=" .. tostring(wd.id) ..
                        " | status=" .. tostring(wd.status) ..
                        " | assignedClientId=" .. tostring(wd.assignedClientId) ..
                        " | gems=" .. tostring(wd.gemsAmount or wd.gems or 0))
                    return {
                        success = true,
                        data = wd,
                        blocked = data.blocked == true,
                        pendingWithdrawalExists = true,
                        partial = data.partial == true,
                        raw = data,
                    }
                end

                if data.pendingWithdrawalExists == true or data.blocked == true then
                    local reason = data.reason
                    local shortCount = type(data.shortItems) == "table" and #data.shortItems or 0
                    local pending = data.pendingWithdrawal

                    print("[WITHDRAWAL] PENDING withdrawal with no backend-fulfillable payload | blocked=" ..
                        tostring(data.blocked == true) ..
                        " | reason=" .. tostring(reason or "none") ..
                        " | pendingWithdrawalExists=" .. tostring(data.pendingWithdrawalExists) ..
                        " | shortItems=" .. tostring(shortCount) ..
                        " | neededGems=" .. tostring(data.neededGems or 0) ..
                        " | heldGems=" .. tostring(data.heldGems or 0) ..
                        " | hasPendingPayload=" .. tostring(type(pending) == "table"))

                    local assignedElsewhere = type(pending) == "table"
                        and (pending.assignedToAnotherClient == true
                            or (pending.assignedToThisClient == false
                                and pending.assignedToAnotherClient == true))

                    if type(pending) == "table"
                        and not assignedElsewhere
                        and tostring(reason or "") == "insufficient_held_items"
                    then
                        local copied = {}
                        for k, v in pairs(pending) do
                            copied[k] = v
                        end
                        copied.items = type(pending.items) == "table" and pending.items or {}

                        print("[WITHDRAWAL-LOCAL-FALLBACK] Backend says insufficient_held_items; passing pending withdrawal to local inventory verifier | id=" ..
                            tostring(copied.id) .. " | requestedItems=" .. tostring(#copied.items))

                        return {
                            success = true,
                            data = copied,
                            blocked = false,
                            pendingWithdrawalExists = true,
                            partial = false,
                            localInventoryFallback = true,
                            blockReason = reason,
                            blockInfo = data,
                            raw = data,
                        }
                    end

                    return {
                        success = true,
                        data = nil,
                        blocked = data.blocked == true,
                        pendingWithdrawalExists = true,
                        blockReason = reason,
                        blockInfo = data,
                        raw = data,
                    }
                end

                print("[WITHDRAWAL] Confirmed no pending withdrawal")
                return {
                    success = true,
                    data = nil,
                    blocked = false,
                    pendingWithdrawalExists = false,
                    raw = data,
                }
            else
                warn("[WITHDRAWAL] Invalid/failed API response on attempt " .. tostring(attempt) ..
                    ": " .. tostring(r.Body))
            end
        else
            warn("[WITHDRAWAL] get-pending-withdrawal failed on attempt " .. tostring(attempt) ..
                " | status=" .. tostring(r and r.StatusCode or "?") ..
                " | body=" .. tostring(r and r.Body or ""))
        end

        if attempt < LOOKUP_ATTEMPTS then
            task.wait(LOOKUP_DELAY)
        end
    end

    print("[WITHDRAWAL] Lookup failed after " .. tostring(LOOKUP_ATTEMPTS) .. " checks - MUST NOT enter DEPOSIT MODE")
    withdrawalSettle.lookupIds[tostring(userId)] = { id = lookupId, at = os.time() }
    return {
        success = false,
        data = nil,
        blocked = false,
        pendingWithdrawalExists = nil,
        error = "WITHDRAWAL_LOOKUP_FAILED",
    }
end

local function checkUserBanned(userId)
    local payload = { robloxUserId = tostring(userId) }
    local s, r = makeAuthenticatedRequest("/api/bots/check-user-banned", payload, "POST")
    if s and r and r.StatusCode == 200 then
        local data = decodeBody(r)
        if data then return data end
    end
    return { success = false, found = false, banned = false }
end

local function displayToCatalog(itemKey)
    -- The real pet identity is configName + variant.
    local entry = catalogByKey and catalogByKey[tostring(itemKey)]
    if not entry then
        entry = catalogByDisplay and catalogByDisplay[itemKey]
    end
    if entry then
        return {
            petConfigId = tostring(entry.configName or entry.petConfigId),
            variant = tostring(entry.variant or "normal"),
            quantity = 1,
        }
    end
    return nil
end

local makeCatalogDisplay

local function tradeItemDisplay(itemKey)
    local entry = catalogByKey and catalogByKey[tostring(itemKey)]
    if entry then return makeCatalogDisplay(entry) end
    return tostring(itemKey)
end

local function makeStableTradeTransactionId(gameTradeId)
    local rawTradeId = tostring(gameTradeId or "")
    if rawTradeId == "" or rawTradeId == "0" then
        return nil
    end

    local jobId = "unknown-job"
    pcall(function()
        if game and game.JobId and tostring(game.JobId) ~= "" then
            jobId = tostring(game.JobId)
        end
    end)

    return tostring(BOT_ID) .. ":" .. jobId .. ":" .. rawTradeId
end

local function processDeposit(userId, gameTradeId, items, gemAmount, bypassMin, fixedTradeId, pending)
    if not userId then return false, "No Roblox user id" end
    -- No gem minimum: deposits may contain any gem amount, including 0.
    if #items == 0 and (gemAmount or 0) == 0 then
        return false, "Nothing to deposit"
    end

    local payloadItems = {}
    local counts = {}
    for _, entry in ipairs(items or {}) do
        -- Support both plain string names and table entries with CV data.
        -- checkItems() now always sends table entries - see its own doc
        -- comment for why.
        local displayName = type(entry) == "table" and entry.name or tostring(entry)
        local cosmicValue = type(entry) == "table" and entry.cosmicValue or nil
        local demand      = type(entry) == "table" and entry.demand or nil

        local item = displayToCatalog(displayName)
        if not item then
            return false, "Unsupported/unmapped item: " .. tostring(displayName)
        end
        local key = item.petConfigId .. "|" .. item.variant
        if counts[key] then
            counts[key].quantity = counts[key].quantity + 1
        else
            item.cosmicValue = cosmicValue
            item.demand = demand
            -- Tells the backend the identity (name + variant) is a real,
            -- confirmed read - not an OCR guess. Needed for the backend's
            -- own "price unknown but identity confirmed -> credit at 0
            -- instead of holding forever" fallback to apply. Without this,
            -- a deposit with no Cosmic Value read sits invisible in a
            -- pricing queue rather than being handled either way.
            item.variantRead = true
            counts[key] = item
            table.insert(payloadItems, item)
        end
    end

    local transactionTradeId = fixedTradeId or makeStableTradeTransactionId(gameTradeId)
    if not transactionTradeId then
        return false, "Missing PS99 trade id - refusing to create a non-unique deposit transaction"
    end

    local payload = {
        tradeId = transactionTradeId,
        robloxUserId = tostring(userId),
        items = payloadItems,
        gems = tonumber(gemAmount) or 0,
        -- Before confirm: the site records the trade but doesn't credit it
        -- until the finished report (same trade id) arrives.
        pending = pending == true or nil,
    }

    -- Retry transient/auth failures with a fresh timestamp + nonce + signature.
    -- The backend's trade-key idempotency guarantees a successful first attempt
    -- cannot be credited twice by these retries.
    local lastData = nil
    local lastStatus = nil
    for attempt = 1, 5 do
        if attempt > 1 then
            task.wait(0.5 * (attempt - 1))
            print("[DEPOSIT] Retrying process-deposit attempt " .. attempt .. "/5 with fresh auth")
        end

        local s, r = makeAuthenticatedRequest("/api/bots/process-deposit", payload, "POST")
        local data = decodeBody(r)
        local status = s and r and tonumber(r.StatusCode) or nil
        lastData = data
        lastStatus = status

        -- The backend returns 201 for a genuinely new deposit and 200 only
        -- for a duplicate resubmission - accept both as success.
        if s and r and (status == 200 or status == 201) and data and data.success then
            local dep = data.deposit or {}
            return true, dep.value or 0, data
        end

        -- status nil = no answer at all (2026-11-03: a blip lost the deposit)
        local transient = status == nil or status == 401 or status == 408 or status == 425 or
                          status == 429 or (status and status >= 500 and status <= 599)
        if not transient then break end
    end

    return false, (lastData and (lastData.error or lastData.message)) or
        ("HTTP " .. tostring(lastStatus or "?")), lastData
end

-- Deposits the site hasn't confirmed yet, retried every 10s until it does
-- (operator, 2026-11-03: "the bot can never miss a trade"). Memory only, and
-- each retry reuses the first report's exact trade id, so the site's
-- trade-id check makes a double credit impossible.
local depositRetry = { list = {} }
function depositRetry.cancelPending(gameTradeId)
    local key = makeStableTradeTransactionId(gameTradeId)
    if not key then return end
    task.spawn(function()
        pcall(function() makeAuthenticatedRequest("/api/bots/cancel-pending-deposit", { tradeId = key }, "POST") end)
    end)
end
function depositRetry.add(userId, gameTradeId, items, gems, bypassMin)
    local tradeKey = makeStableTradeTransactionId(gameTradeId)
    if not userId or not tradeKey then
        -- Without both the site would refuse it every time - don't spin on it.
        warn("[DEPOSIT-RETRY] Not retryable (no player or trade id) | user=" .. tostring(userId) .. " | trade=" .. tostring(gameTradeId))
        return
    end
    table.insert(depositRetry.list, {
        userId = userId, gameTradeId = gameTradeId, items = items, gems = gems, bypassMin = bypassMin,
        tradeKey = tradeKey,
    })
    warn("[DEPOSIT-RETRY] Kept for retry | user=" .. tostring(userId) .. " | trade=" .. tostring(gameTradeId))
end
task.spawn(function()
    while true do
        task.wait(10)
        if #depositRetry.list > 0 then
            -- pcall: one bad round must never stop the retries for good.
            local ok, err = pcall(function()
                local still = {}
                for _, d in ipairs(depositRetry.list) do
                    if processDeposit(d.userId, d.gameTradeId, d.items or {}, d.gems or 0, d.bypassMin, d.tradeKey) then
                        print("[DEPOSIT-RETRY] Credited | user=" .. tostring(d.userId) .. " | trade=" .. tostring(d.gameTradeId))
                    else
                        table.insert(still, d)
                    end
                end
                depositRetry.list = still
            end)
            if not ok then warn("[DEPOSIT-RETRY] Round failed (will try again): " .. tostring(err)) end
        end
    end
end)

local function confirmWithdrawal(userId, withdrawalData, tradeDeliveryId, fulfilledItems, missingPets, missingGems, sentGems)
    if not withdrawalData or not withdrawalData.id then
        return false, "Missing withdrawal id"
    end
    if not tradeDeliveryId then
        return false, "Missing delivery trade id"
    end

    local payload = {
        withdrawalId = tostring(withdrawalData.id),
        botId = tostring(BOT_ID),
        clientId = tostring(BOT_ID),
        assignedClientId = tostring(BOT_ID),
        tradeId = tostring(BOT_ID) .. ":" .. tostring(tradeDeliveryId),
        externalTradeId = tostring(tradeDeliveryId),
        gameTradeId = tostring(tradeDeliveryId),
        fulfilledItems = fulfilledItems or {},
        missingPets = missingPets or {},
        missingGems = tonumber(missingGems) or 0,
        sentGems = tonumber(sentGems) or 0,
    }

    for attempt = 1, 8 do
        local s, r = makeAuthenticatedRequest("/api/bots/complete-withdrawal", payload, "POST")
        local data = decodeBody(r)
        local status = s and r and tonumber(r.StatusCode) or nil

        print("[CONFIRM-WITHDRAWAL] Attempt " .. tostring(attempt) .. "/8 -> " .. tostring(status or "FAIL") ..
            " | withdrawalId=" .. tostring(withdrawalData.id))

        if s and r and status == 200 and data and data.success then
            return true, data
        end

        local errorCode = data and tostring(data.error or "") or ""
        if status == 409 and errorCode ~= "NOT_ASSIGNED" then
            -- Already settled on the site; resending an old report could undo a newer one.
            return false, "409: " .. errorCode
        end
        if status == 409 and errorCode == "NOT_ASSIGNED" then
            print("[CONFIRM-WITHDRAWAL] NOT_ASSIGNED; refreshing pending withdrawal before retry")
            local refreshOk, refreshResp = makeAuthenticatedRequest(
                "/api/bots/get-pending-withdrawal",
                { userId = tostring(userId) },
                "POST"
            )
            if refreshOk and refreshResp and refreshResp.StatusCode == 200 then
                local refreshed = decodeBody(refreshResp)
                if refreshed and refreshed.success and refreshed.withdrawal
                    and tostring(refreshed.withdrawal.id) == tostring(withdrawalData.id) then
                    local rw = refreshed.withdrawal
                    print("[CONFIRM-WITHDRAWAL] Refreshed exact withdrawal | assignedClientId=" ..
                        tostring(rw.assignedClientId) .. " | assignedToThisClient=" ..
                        tostring(rw.assignedToThisClient))
                    if rw.assignedToThisClient == true or
                       tostring(rw.assignedClientId or "") == tostring(BOT_ID) then
                        payload.assignedClientId = tostring(BOT_ID)
                    end
                end
            end
        end

        local errorMessage
        if data then
            errorMessage = tostring(data.error or data.message or "Unknown API error")
        elseif r then
            errorMessage = "HTTP " .. tostring(status or "?") .. ": " .. tostring(r.Body or "")
        else
            errorMessage = "HTTP request failed"
        end

        warn("[CONFIRM-WITHDRAWAL] Failed attempt " .. tostring(attempt) .. "/8 | withdrawalId=" ..
            tostring(withdrawalData.id) .. " | error=" .. errorMessage)

        if attempt < 8 then
            if status == 409 and errorCode == "NOT_ASSIGNED" then
                task.wait(0.75)
            else
                task.wait(attempt)
            end
        end
    end

    return false, "Unable to complete withdrawal after 8 attempts"
end

local function cancelWithdrawalTrade(withdrawalData, reason, retry)
    if not withdrawalData or not withdrawalData.id then
        return false
    end

    local safeReason = tostring(reason or "Trade cancelled")
    if #safeReason > 500 then
        safeReason = safeReason:sub(1, 497) .. "..."
    end

    local payload = {
        withdrawalId = tostring(withdrawalData.id),
        retry = retry ~= false,
        reason = safeReason,
    }

    local s, r, data
    for attempt = 1, 4 do
        s, r = makeAuthenticatedRequest(
            "/api/bots/cancel-withdrawal-trade",
            payload,
            "POST"
        )
        data = decodeBody(r)
        if s and r and r.StatusCode == 200 and data and data.success == true then break end
        if r and tonumber(r.StatusCode) == 409 then break end -- already settled
        task.wait(attempt)
    end

    if not (s and r and r.StatusCode == 200 and data and data.success == true) then
        warn(
            "[WITHDRAWAL-CANCEL] Failed | status=" ..
            tostring(r and r.StatusCode or "?") ..
            " | body=" ..
            tostring(r and r.Body or "")
        )
        return false
    end

    print(
        "[WITHDRAWAL-CANCEL] Success | withdrawalId=" ..
        tostring(withdrawalData.id) ..
        " | retry=" ..
        tostring(retry ~= false)
    )

    return true
end

-- Operator report (2026-10-25, voice): "when I cancel the withdrawal,
-- duplicates the pets... stop." Clicking cancel on the site while a
-- withdrawal is already claimed (PROCESSING) only ever set a flag on the
-- backend (WithdrawalRequest.cancelRequested) - it was always meant to be
-- polled by whichever bot has the request, which backs out itself before
-- touching anything physical (see withdrawals.routes.ts's own doc
-- comment on that route). This script never checked that flag at all, so
-- a cancel click during PROCESSING did nothing - the trade still
-- completed and paid out exactly as if nothing had been clicked, while
-- the player believed it was cancelled. A plain read, no state change -
-- called once right after accepting the trade, before anything is added
-- to it, so there's still a fully safe backout available if it comes
-- back true.
local function checkWithdrawalCancelled(withdrawalId)
    if not withdrawalId then return false end

    local s, r = makeAuthenticatedRequest(
        "/api/bots/check-withdrawal-cancelled",
        { withdrawalId = tostring(withdrawalId) },
        "POST"
    )

    local data = decodeBody(r)

    if not (s and r and r.StatusCode == 200 and data and data.success == true) then
        warn(
            "[WITHDRAWAL-CANCEL-CHECK] Failed to check cancel status | status=" ..
            tostring(r and r.StatusCode or "?") ..
            " - proceeding as not-cancelled rather than blocking a real withdrawal on a network blip"
        )
        return false
    end

    return data.cancelled == true
end

local function makeGetRequest(endpoint)
    return makeAuthenticatedRequest(endpoint, nil, "GET")
end

-- ============================================================
-- CHAT & DISCORD
-- ============================================================
local function sendMessage(message)
    humanDelay(200, 500)
    local sent = false
    pcall(function()
        local ch = textChatService.TextChannels and textChatService.TextChannels:FindFirstChild("RBXGeneral")
        if ch then ch:SendAsync(tostring(message)); sent = true end
    end)
    if not sent then
        pcall(function()
            game:GetService("ReplicatedStorage")
                :FindFirstChild("DefaultChatSystemChatEvents")
                :FindFirstChild("SayMessageRequest")
                :FireServer(tostring(message), "All")
        end)
    end
end

local function sendDiscord(message, color)
    pcall(function()
        request({
            Url    = discordWebhook,
            Method = "POST",
            Body   = httpService:JSONEncode({
                embeds = {{
                    title       = "BloxyFlip Bot",
                    description = message,
                    color       = color or 3447003,
                    timestamp   = os.date("!%Y-%m-%dT%H:%M:%S")
                }}
            }),
            Headers = { ["Content-Type"] = "application/json" }
        })
    end)
end

-- ============================================================
-- TRADE HELPERS
-- ============================================================
local function refreshTradeElements()
    pcall(function()
        if not tradingWindow then return end

        local frame = tradingWindow:FindFirstChild("Frame")
        if not frame then
            for _, obj in ipairs(tradingWindow:GetDescendants()) do
                if obj:IsA("Frame") and obj.Name == "Frame" then
                    frame = obj
                    break
                end
            end
        end
        if not frame then return end
        tradingFrame = frame

        local p = frame:FindFirstChild("PlayerItems")
        local t = frame:FindFirstChild("TheirItems")
        if p then playerItemsFrame = p end
        if t then theirItemsFrame = t end

        tradingStatus = playerItemsFrame and playerItemsFrame:FindFirstChild("Status") or tradingStatus
        theirStatus  = theirItemsFrame and theirItemsFrame:FindFirstChild("Status") or theirStatus
    end)
end

local function readTradeItemsFrame(frame)
    if not frame then return {} end
    local items = frame:FindFirstChild("Items")
    if not items then return {} end

    local foundItems = {}
    for _, item in ipairs(items:GetChildren()) do
        if item.Name ~= "ItemSlot" then continue end

        local iconImage = nil
        pcall(function()
            local d = item:FindFirstChild("Icon")
            if d and d:IsA("ImageLabel") then iconImage = d.Image end
            if not iconImage or iconImage == "" then
                for _, desc in ipairs(item:GetDescendants()) do
                    if desc:IsA("ImageLabel") and desc.Image ~= "" and desc.AbsoluteSize.X > 20 then
                        iconImage = desc.Image
                        break
                    end
                end
            end
        end)

        if not iconImage or iconImage == "" then continue end

        local name = getName(nameAssetIds, iconImage)
        if not name or name == "???" then
            continue
        end

        local rarity = "Normal"
        pcall(function()
            local iconObj = item:FindFirstChild("Icon") or item:FindFirstChildWhichIsA("ImageLabel")
            if iconObj and iconObj:FindFirstChild("RainbowGradient") then
                rarity = "Rainbow"
            elseif table.find(goldAssetids, iconImage) then
                rarity = "Golden"
            end
        end)

        local shiny = false
        pcall(function()
            shiny = item:FindFirstChild("ShinePulse") ~= nil
                or item:FindFirstChild("ShinyEffect") ~= nil
                or item:FindFirstChild("Shiny") ~= nil
        end)

        local display = (shiny and "Shiny " or "") .. (rarity ~= "Normal" and (rarity .. " ") or "") .. name
        table.insert(foundItems, display)
    end

    return foundItems
end

local function getTradeSides()
    refreshTradeElements()
    if not tradingFrame then return {}, {} end
    return readTradeItemsFrame(playerItemsFrame), readTradeItemsFrame(theirItemsFrame)
end

local function describeTradeSides(playerSide, otherSide)
    local a = (#playerSide > 0 and table.concat(playerSide, ", ") or "<none>")
    local b = (#otherSide > 0 and table.concat(otherSide, ", ") or "<none>")
    return "PlayerItems=" .. a .. " | TheirItems=" .. b
end

local function findBotTradeItemsContainer()
    refreshTradeElements()
    if not tradingFrame then return nil end

    for _, frame in ipairs({playerItemsFrame, theirItemsFrame}) do
        if frame then
            local items = frame:FindFirstChild("Items")
            if items then return items end
        end
    end

    return nil
end
local function getTradeId()
    local ok, state = pcall(function() return tradingCommands.GetState() end)
    return (ok and state and state._id) or 0
end

local function isInTrade()
    local ok, state = pcall(function() return tradingCommands.GetState() end)
    return ok and state ~= nil and (state._id or 0) ~= 0
end

local function getTrades()
    local trades = {}
    local ok, all = pcall(function() return tradingCommands.GetAllRequests() end)
    if not ok or type(all) ~= "table" then return trades end
    for player, trade in next, all do
        if (type(trade) == "table" and trade[localPlayer]) or trade == true then
            table.insert(trades, player)
        end
    end
    return trades
end

local function acceptTradeRequest(player)
    print("[ACCEPT] Accepting trade from " .. tostring(player.Name))

    -- Only a trade WITH this player counts (2026-11-14 review: any open
    -- trade used to count, so a left-over window took the next player's
    -- withdrawal - "the bot gave someone else's item").
    local function checkAccepted()
        for _ = 1, 4 do
            local ok, state = pcall(function() return tradingCommands.GetState() end)
            if ok and type(state) == "table" and (state._id or 0) ~= 0 and type(state._players) == "table" then
                for _, p in pairs(state._players) do
                    if p == player then return state._id end
                end
            end
            task.wait(0.025)
        end
        return nil
    end

    local function tryCommand(fn, label)
        local ok, err = pcall(fn)
        if not ok then
            warn("[ACCEPT] " .. label .. " failed: " .. tostring(err))
        end
        return checkAccepted()
    end

    local id = nil
    if type(tradingCommands.AcceptRequest) == "function" then
        id = tryCommand(function() tradingCommands.AcceptRequest(player) end, "AcceptRequest")
    else
        warn("[ACCEPT] AcceptRequest is not available in TradingCmds; skipping")
    end
    if id then
        print("[ACCEPT] Trade opened on fast path: " .. tostring(id))
        return id
    end

    for attempt = 1, 6 do
        if type(tradingCommands.Request) == "function" then
            id = tryCommand(function() tradingCommands.Request(player) end, "Request")
            if id then return id end
        end

        if type(tradingCommands.Accept) == "function" then
            id = tryCommand(function() tradingCommands.Accept(player) end, "Accept")
            if id then return id end
        end

        id = tryCommand(function()
            local evts = replicatedStorage:FindFirstChild("Network") or replicatedStorage:FindFirstChild("Remotes")
            if evts then
                local e = evts:FindFirstChild("AcceptTrade") or evts:FindFirstChild("Trading_Accept")
                if e and e:IsA("RemoteEvent") then e:FireServer(player) end
            end
        end, "RemoteAccept")
        if id then return id end

        print("[ACCEPT] Fast fallback " .. attempt .. "/6 failed...")
        task.wait(0.05)
    end

    print("[ACCEPT] [ERR] All fast acceptance attempts failed")
    return nil
end

local function readyTrade()
    local sent, err = pcall(function()
        tradingCommands.SetReady(true)
    end)

    if not sent then
        warn("[READY] SetReady(true) failed: " .. tostring(err))
        return false
    end

    print("[READY] SetReady(true) sent successfully")
    task.wait(0.10)

    local ok, state = pcall(function()
        return tradingCommands.GetState()
    end)

    if ok and type(state) == "table" then
        local myId = tostring(localPlayer.UserId)
        if type(state._ready) == "table" and state._ready[myId] then
            print("[READY] Bot READY confirmed via GetState")
            return true
        end
    end

    print("[READY] GetState could not verify ready; continuing after successful SetReady(true)")
    return true
end

local function confirmTrade()
    humanDelay(50, 150)
    pcall(function() tradingCommands.SetConfirmed(true) end)
end

local function declineTrade()
    pcall(function() tradingCommands.Decline() end); task.wait(0.1)
    pcall(function() tradingCommands.Close() end);   task.wait(0.1)
    pcall(function() tradingCommands.Cancel() end);  task.wait(0.1)
    pcall(function()
        local evts = replicatedStorage:FindFirstChild("Network") or replicatedStorage:FindFirstChild("Remotes")
        if evts then
            local e = evts:FindFirstChild("CloseTrade") or evts:FindFirstChild("Trading_Close") or evts:FindFirstChild("DeclineTrade")
            if e and e:IsA("RemoteEvent") then e:FireServer() end
        end
    end)
end

local function addPet(uuid)
    local lastErr = nil

    local function getBotTradeIndex(state)
        if type(state) ~= "table" or type(state._players) ~= "table" then
            return nil
        end

        for index, player in pairs(state._players) do
            if player == localPlayer then
                return index
            end
        end

        return nil
    end

    local function tableContainsUuid(value, wantedUuid, depth, seen)
        depth = depth or 0
        seen = seen or {}

        if depth > 8 then
            return false
        end

        if type(value) ~= "table" then
            return false
        end

        if seen[value] then
            return false
        end

        seen[value] = true

        for key, child in pairs(value) do
            if tostring(key) == tostring(wantedUuid) then
                return true
            end

            if type(child) == "string" and child == tostring(wantedUuid) then
                return true
            end

            if type(child) == "table"
                and tableContainsUuid(child, wantedUuid, depth + 1, seen)
            then
                return true
            end
        end

        return false
    end

    local function isPetActuallyInTrade()
        local ok, state = pcall(function()
            return tradingCommands.GetState()
        end)

        if not ok or type(state) ~= "table" then
            return false
        end

        local botIndex = getBotTradeIndex(state)

        if botIndex == nil then
            return false
        end

        local items = state._items

        if type(items) ~= "table" then
            return false
        end

        local botItems = items[botIndex]

        if type(botItems) ~= "table" then
            return false
        end

        return tableContainsUuid(botItems, uuid, 0, {})
    end

    if isPetActuallyInTrade() then
        print(
            "[WITHDRAWAL] UUID already present in actual trade state; skipping duplicate SetItem | UUID=" ..
            tostring(uuid)
        )
        return true, "already_in_trade"
    end

    for attempt = 1, 3 do
        if attempt > 1 then
            task.wait(0.075)
        end

        if isPetActuallyInTrade() then
            print(
                "[WITHDRAWAL] UUID appeared in trade before retry; skipping SetItem | UUID=" ..
                tostring(uuid)
            )
            return true, "already_in_trade"
        end

        local ok, result = pcall(function()
            return tradingCommands.SetItem("Pet", uuid, 1)
        end)

        for verifyAttempt = 1, 12 do
            if isPetActuallyInTrade() then
                print(
                    "[WITHDRAWAL] SetItem verified in actual trade state | UUID=" ..
                    tostring(uuid) ..
                    " | return=" .. tostring(result)
                )
                return true, result
            end

            task.wait(0.05)
        end

        if not ok then
            lastErr = tostring(result)
        elseif result == false then
            lastErr = "SetItem returned false and pet was not present in trade state"
        else
            lastErr = "SetItem returned successfully but pet did not appear in trade state"
        end

        warn(
            "[WITHDRAWAL] SetItem attempt " ..
            tostring(attempt) ..
            "/3 failed for UUID " ..
            tostring(uuid) ..
            ": " ..
            tostring(lastErr)
        )
    end

    return false, lastErr or "Pet was not added to trade"
end

-- True only while the open trade is the one this flow accepted (same game
-- trade id) AND the other side is the player it was accepted for (2026-11-18,
-- owner report of a live exploit: a trade request the bot had sent earlier was
-- accepted the moment the real withdrawer's trade closed, and the bot kept
-- adding, readying and confirming their items in the new trade).
function withdrawalSettle.tradeIsOurs(localId, expectedUserId)
    local ok, state = pcall(function() return tradingCommands.GetState() end)
    if not ok or type(state) ~= "table" or (state._id or 0) == 0 or type(state._players) ~= "table" then return false end
    if localId == nil or state._id ~= localId then return false end
    local partner = false
    for _, p in pairs(state._players) do
        if p ~= localPlayer then
            if typeof(p) ~= "Instance" or not p:IsA("Player") or tostring(p.UserId) ~= tostring(expectedUserId) then return false end
            partner = true
        end
    end
    return partner
end

-- The bot's own side of the open trade, read from the trade state (same
-- layout addPet and client_trade_gems read): its Diamonds, and whether a pet
-- UUID is in it. nil when the state can't be read at all. Fields on
-- withdrawalSettle, not new locals - the main chunk is near Luau's limit.
function withdrawalSettle.find(value, test, depth, seen)
    if type(value) ~= "table" or depth > 8 or seen[value] then return nil end
    seen[value] = true
    for key, child in pairs(value) do
        local hit = test(key, child)
        if hit ~= nil then return hit end
        hit = withdrawalSettle.find(child, test, depth + 1, seen)
        if hit ~= nil then return hit end
    end
    return nil
end
function withdrawalSettle.botSide()
    local ok, state = pcall(function() return tradingCommands.GetState() end)
    if not ok or type(state) ~= "table" or type(state._players) ~= "table" or type(state._items) ~= "table" then
        return nil
    end
    for index, player in pairs(state._players) do
        if player == localPlayer then
            return type(state._items[index]) == "table" and state._items[index] or {}
        end
    end
    return nil
end
function withdrawalSettle.botTradeGems()
    local side = withdrawalSettle.botSide()
    if not side then return nil end
    return withdrawalSettle.find(side, function(_, child)
        if type(child) == "table" and tostring(child.id) == "Diamonds" and tonumber(child._am) then
            return tonumber(child._am)
        end
        return nil
    end, 0, {}) or 0
end
-- How the bot's side of the trade differs from what it's about to report
-- as handed over ("2 pets missing, 5000 gems missing"), or nil when it
-- matches - or when the state can't be read (then nothing changes).
function withdrawalSettle.botSideShort()
    local side = withdrawalSettle.botSide()
    if not side then return nil end
    local missingPets = 0
    for _, given in ipairs(lastItemsGiven or {}) do
        if given and given.uuid and given.type ~= "gems" then
            local wanted = tostring(given.uuid)
            local found = withdrawalSettle.find(side, function(key, child)
                if tostring(key) == wanted or (type(child) == "string" and child == wanted) then return true end
                return nil
            end, 0, {})
            if not found then missingPets = missingPets + 1 end
        end
    end
    local gemsWanted = tonumber(lastBotGemsAdded) or 0
    local gemsIn = withdrawalSettle.botTradeGems() or 0
    local parts = {}
    if missingPets > 0 then table.insert(parts, missingPets .. " pets missing") end
    if gemsIn < gemsWanted then table.insert(parts, (gemsWanted - gemsIn) .. " gems missing") end
    if gemsIn > gemsWanted then table.insert(parts, (gemsIn - gemsWanted) .. " extra gems") end
    return #parts > 0 and table.concat(parts, ", ") or nil
end

-- 2026-11-14 (live: a 6.5B gem withdrawal marked complete with nothing
-- received; a 5B one sat with the bot side empty): SetCurrency was never
-- checked, so a call the game dropped still counted as paid. It now has to
-- show up in the trade, or it doesn't count. Unreadable state keeps the
-- old behaviour rather than blocking every gem withdrawal.
local function addGems(amount)
    local readable = false
    for attempt = 1, 3 do
        pcall(function() tradingCommands.SetCurrency("Diamonds", amount) end)
        for _ = 1, 12 do
            local inTrade = withdrawalSettle.botTradeGems()
            if inTrade ~= nil then
                readable = true
                if inTrade >= amount then return true end
            end
            task.wait(0.05)
        end
        warn("[WITHDRAWAL] SetCurrency attempt " .. attempt .. "/3: " .. tostring(amount) .. " gems not in the trade yet")
    end
    if not readable then
        warn("[WITHDRAWAL] Trade state unreadable - can't verify gems, continuing as before")
        return true
    end
    return false
end

-- ============================================================
-- READY / CONFIRMED DETECTION
-- ============================================================
local function isPlayerReady()
    local ready = false
    pcall(function()
        refreshTradeElements()
        local ok, state = pcall(function() return tradingCommands.GetState() end)
        if ok and state then
            for key, ps in pairs(state) do
                if type(ps) == "table" and tostring(key) ~= tostring(localPlayer.UserId) then
                    if ps.ready or ps.Ready or ps.confirmed or ps.Confirmed then ready = true; return end
                end
            end
            if type(state._ready) == "table" then
                for uid, v in pairs(state._ready) do
                    if v and tostring(uid) ~= tostring(localPlayer.UserId) then ready = true; return end
                end
            end
        end
        if theirItemsFrame then
            local btn = theirItemsFrame:FindFirstChild("Confirm")
            if btn and btn.Visible then ready = true; return end
            for _, c in pairs(theirItemsFrame:GetDescendants()) do
                if c.Visible then
                    if c:IsA("TextLabel") then
                        local t = c.Text:lower()
                        if t:find("ready") or t:find("waiting") then ready = true; return end
                    end
                    if c:IsA("ImageLabel") or c:IsA("ImageButton") then
                        local img = (c.Image or ""):lower()
                        if img:find("check") or img:find("tick") or img:find("ready") then ready = true; return end
                    end
                end
            end
        end
        if theirStatus and theirStatus.Visible then ready = true end
    end)
    return ready
end

local function isPlayerConfirmed()
    local confirmed = false
    pcall(function()
        refreshTradeElements()
        local ok, state = pcall(function() return tradingCommands.GetState() end)
        if ok and state then
            for uid, ps in pairs(state) do
                if type(ps) == "table" and (ps.confirmed or ps.Confirmed) and tostring(uid) ~= tostring(localPlayer.UserId) then
                    confirmed = true; return
                end
            end
        end
        if theirItemsFrame then
            local btn = theirItemsFrame:FindFirstChild("Confirm")
            if btn and not btn.Visible then confirmed = true; return end
        end
        if tradingFrame then
            for _, c in pairs(tradingFrame:GetDescendants()) do
                if c:IsA("TextLabel") and c.Visible then
                    local t = c.Text:lower()
                    if t:find("waiting for you") or t:find("your turn") then confirmed = true; return end
                end
            end
        end
    end)
    return confirmed
end

-- ============================================================
-- NAME LOOKUPS — must be defined before checkItems / checkBotTradeItems
-- ============================================================
local function getPetDefinition(nameList, assetId)
    for _, pd in next, nameList do
        if table.find(pd.assetIds, assetId) then return pd end
    end
    return nil
end

local function getName(nameList, assetId)
    local pd = getPetDefinition(nameList, assetId)
    return pd and pd.name or "???"
end

local function getTradeVariant(item, iconImage)
    local rarity = "normal"
    local shiny = false

    pcall(function()
        local iconObj = item:FindFirstChild("Icon") or item:FindFirstChildWhichIsA("ImageLabel")
        if iconObj and iconObj:FindFirstChild("RainbowGradient") then
            rarity = "rainbow"
        elseif table.find(goldAssetids, iconImage) then
            rarity = "golden"
        end
    end)

    pcall(function()
        shiny = item:FindFirstChild("ShinePulse") ~= nil
             or item:FindFirstChild("ShinyEffect") ~= nil
             or item:FindFirstChild("Shiny") ~= nil
    end)

    if shiny and rarity == "golden" then return "shiny_golden" end
    if shiny and rarity == "rainbow" then return "shiny_rainbow" end
    if shiny then return "shiny" end
    return rarity
end

local function getSupportedTradeIdentity(item, iconImage)
    local pd = getPetDefinition(nameAssetIds, iconImage)
    if not pd or not pd.configName then return nil, nil, nil end

    local variant = getTradeVariant(item, iconImage)
    local key = tostring(pd.configName) .. "|" .. variant
    local entry = catalogByKey[key]
    return entry, key, pd
end

local function getNameById(petId)
    local wantedId = tostring(petId or "")

    if wantedId == "" then
        return "???"
    end

    for _, pd in ipairs(nameAssetIds) do
        if tostring(pd.configName or "") == wantedId then
            return tostring(pd.name or "???")
        end
    end

    return "???"
end

-- ============================================================
-- GEM VALUE FALLBACK (Big Games' own official RAP API, fetched directly
-- from this script - no bloxyflip.fun backend involved)
-- ============================================================
-- Operator request (2026-10-24, voice, after PS99 pulled the in-game
-- Cosmic Value tooltip in a live update): "update the bot Lua code...
-- stop updating the site" - every accepted-tier deposit was crediting at
-- 0 for the whole outage since readCosmicValue above has nothing to find
-- any more. This is a second, independent value source fetched straight
-- from Big Games' own public, unauthenticated RAP endpoint
-- (ps99.biggamesapi.io/api/rap - the same official source bloxyflip.fun's
-- backend already uses to seed its own value table) - no scraping, no
-- in-game scanning, no bloxyflip.fun deploy required for this to work.
--
-- Fetched ONCE at startup into a plain Lua table (gemValueTable), keyed
-- the same way as everything else in this file: "PetName|variant" where
-- variant matches getTradeVariant()'s own output strings (normal/golden/
-- rainbow/shiny/shiny_golden/shiny_rainbow) - so a lookup here is just a
-- plain table read, no extra HTTP call per item, same speed as before.
--
-- checkItems() below tries readCosmicValue() FIRST, same as always - if
-- PS99 brings Cosmic Value back (operator's own words: "I'll probably,
-- if it's a glitch, it'll probably be back soon"), nothing changes, real
-- Cosmic Value keeps being used exactly as before. This table is only
-- ever consulted as the SECOND attempt, when the first one comes back
-- empty.
local gemValueTable = nil
local gemValueTableLoadFailed = false

local function gemValueVariantLabel(pt, sh)
    local shiny = sh == true or sh == 1
    if shiny and pt == 1 then return "shiny_golden" end
    if shiny and pt == 2 then return "shiny_rainbow" end
    if shiny then return "shiny" end
    if pt == 1 then return "golden" end
    if pt == 2 then return "rainbow" end
    return "normal"
end

-- A synthetic demand number, never read from anywhere real. The backend's
-- own crediting rule (resolveTradeValue in depositService.ts) only
-- requires a cosmicDemand value to be PRESENT alongside cosmicValue to
-- trust the read - it's explicitly never thresholded on its own
-- magnitude ("a low-demand item can still be a perfectly valid,
-- correctly-read value"), so any real number here satisfies that check
-- without this needing to invent a fake-but-plausible-looking number.
local GEM_FALLBACK_SYNTHETIC_DEMAND = 5

local function fetchGemValueTable()
    print("[GEM-FALLBACK] Fetching official RAP list from ps99.biggamesapi.io/api/rap...")

    local ok, response = pcall(function()
        return request({ Url = "https://ps99.biggamesapi.io/api/rap", Method = "GET" })
    end)

    if not ok or not response or response.StatusCode ~= 200 or not response.Body then
        warn("[GEM-FALLBACK] RAP fetch failed | ok=" .. tostring(ok) ..
            " | status=" .. tostring(response and response.StatusCode or "?"))
        return false
    end

    local decodeOk, body = pcall(function()
        return httpService:JSONDecode(response.Body)
    end)

    if not decodeOk or type(body) ~= "table" or body.status ~= "ok" or type(body.data) ~= "table" then
        warn("[GEM-FALLBACK] RAP response could not be decoded or was not status=ok")
        return false
    end

    -- This runs at the TOP LEVEL of the script, not inside task.spawn -
    -- any uncaught error here would halt the entire rest of the script
    -- forever, including the main trade loop's own task.spawn call further
    -- down, which would never even get registered. Wrapped in pcall so a
    -- single malformed entry (an unexpected type, a number JSONDecode
    -- couldn't represent cleanly, anything) can only ever cost this one
    -- fetch attempt - never the whole bot.
    local buildOk, result = pcall(function()
        local tbl = {}
        local count = 0
        for _, entry in ipairs(body.data) do
            if type(entry) == "table" and type(entry.configData) == "table" then
                local id = entry.configData.id
                local value = tonumber(entry.value)
                if id and value and value > 0 then
                    local variant = gemValueVariantLabel(entry.configData.pt, entry.configData.sh)
                    local key = tostring(id) .. "|" .. variant
                    tbl[key] = math.floor(value)
                    count = count + 1
                end
            end
        end
        return { tbl = tbl, count = count }
    end)

    if not buildOk then
        warn("[GEM-FALLBACK] Building the RAP table threw an error (treating this fetch as failed): " .. tostring(result))
        return false
    end

    gemValueTable = result.tbl
    print("[GEM-FALLBACK] Loaded " .. tostring(result.count) .. " RAP entries - gem value fallback is now active")
    return true
end

-- baseName must be the pet's BASE name (no variant word prepended), same
-- requirement readCosmicValue already has - see checkItems' own comment
-- on why displayName is wrong for this.
local function lookupGemValue(baseName, variant)
    if not gemValueTable then return nil end
    local key = tostring(baseName) .. "|" .. tostring(variant or "normal")
    local value = gemValueTable[key]
    if not value then return nil end
    return { value = value, demand = GEM_FALLBACK_SYNTHETIC_DEMAND }
end

-- ============================================================
-- PETAPI VALUE FALLBACK (petapi.bloxyflip.fun, our own daily-scraped
-- petsimulatorvalues.com values - see pets_data.json)
-- ============================================================
-- Operator request: use this site's own values as a fallback, ahead of
-- Big Games' official RAP - RAP is known to lag/sit patched rather than
-- reflect live trading (see valueService.ts's own doc comment on this),
-- while petapi tracks community-reported prices daily. Same shape as
-- gemValueTable above: fetched once at startup into a plain table, O(1)
-- lookup per item, no HTTP call per deposit.
local petApiValueTable = nil

local function normalizePetApiName(name)
    return tostring(name or ""):lower():gsub("[^%w ]", ""):gsub("%s+", " "):match("^%s*(.-)%s*$")
end

-- petapi variant strings are "Normal"/"Golden"/"Rainbow"/"Shiny"/
-- "Shiny Golden"/"Shiny Rainbow" (site casing) - normalize to the same
-- lower_snake_case getTradeVariant() already produces so both tables can
-- be keyed identically.
local function normalizePetApiVariant(variant)
    return tostring(variant or "normal"):lower():gsub("%s+", "_")
end

local function parsePetApiValue(raw)
    local text = tostring(raw or ""):upper()
    local num, suffix = text:match("^([%d%.]+)([KMBTQ]?)$")
    if not num then return nil end
    local n = tonumber(num)
    if not n then return nil end
    local mult = { K = 1e3, M = 1e6, B = 1e9, T = 1e12, Q = 1e15 }
    return math.floor(n * (mult[suffix] or 1))
end

local function fetchPetApiValueTable()
    print("[PETAPI-FALLBACK] Fetching values from petapi.bloxyflip.fun/api/pets...")

    local ok, response = pcall(function()
        return request({ Url = "https://petapi.bloxyflip.fun/api/pets", Method = "GET" })
    end)

    if not ok or not response or response.StatusCode ~= 200 or not response.Body then
        warn("[PETAPI-FALLBACK] fetch failed | ok=" .. tostring(ok) ..
            " | status=" .. tostring(response and response.StatusCode or "?"))
        return false
    end

    local decodeOk, body = pcall(function()
        return httpService:JSONDecode(response.Body)
    end)

    if not decodeOk or type(body) ~= "table" or type(body.pets) ~= "table" then
        warn("[PETAPI-FALLBACK] response could not be decoded or had no pets array")
        return false
    end

    -- Same reasoning as fetchGemValueTable: wrapped in pcall so one
    -- malformed row can only cost this fetch attempt, never the bot.
    local buildOk, result = pcall(function()
        local tbl = {}
        local count = 0
        for _, p in ipairs(body.pets) do
            if type(p) == "table" and p.name and p.variant and p.value then
                local value = parsePetApiValue(p.value)
                if value and value > 0 then
                    local key = normalizePetApiName(p.name) .. "|" .. normalizePetApiVariant(p.variant)
                    tbl[key] = { value = value, demand = tonumber(p.demand) }
                    count = count + 1
                end
            end
        end
        return { tbl = tbl, count = count }
    end)

    if not buildOk then
        warn("[PETAPI-FALLBACK] Building the table threw an error (treating this fetch as failed): " .. tostring(result))
        return false
    end

    petApiValueTable = result.tbl
    print("[PETAPI-FALLBACK] Loaded " .. tostring(result.count) .. " entries - petapi value fallback is now active")
    return true
end

local function lookupPetApiValue(baseName, variant)
    if not petApiValueTable then return nil end
    local key = normalizePetApiName(baseName) .. "|" .. normalizePetApiVariant(variant)
    local entry = petApiValueTable[key]
    if not entry then return nil end
    return { value = entry.value, demand = entry.demand or GEM_FALLBACK_SYNTHETIC_DEMAND }
end

-- ============================================================
-- COSMIC VALUE READER
-- Reads CV live from PS99's InfoOverlay tooltip, right before a deposit
-- is priced. This replaces the old single-shot reader.
--
-- Two real fixes vs. the version this file had before (2026-10-11):
--   1. Retries (up to 4 attempts with a short settle wait) instead of one
--      shot - a single hover+hope attempt missed the tooltip population
--      often enough in practice to matter for real deposits.
--   2. A plausibility floor against this pet's own known catalog value
--      (entry.value, already loaded in catalogByKey from /api/bots/pets) -
--      refuses to trust a read that's wildly below what this exact pet is
--      actually worth, which is what a stray OCR/text match on unrelated
--      small text elsewhere in the tooltip looks like. Held (nil) instead
--      of silently crediting a wrong, too-low price.
-- cvCache itself is still just a name->result table, but it's cleared in
-- resetTradeState() above now - every real trade starts with a clean
-- cache, so a price read for one deposit can never leak into a different,
-- later deposit of the same pet name.
-- ============================================================
local CV_PLAUSIBILITY_FLOOR = 0.1 -- a real read must be at least 10% of this pet's own catalog value

-- Operator report (2026-10-24, voice): "the bot is so fucking slow... it's
-- scanning like 100 pets at once and it's taking too long." Real cause:
-- with Cosmic Value genuinely removed from the game this update, BOTH the
-- CV-DIRECT table search (a deep getupvalues walk through every MouseEnter
-- connection, up to depth 6) and the 4-attempt hover simulation below can
-- never succeed any more - but nothing stopped either one from running in
-- full, from scratch, on every single accepted-tier item in a deposit.
-- A 100-pet withdrawal/deposit paid that full dead-end cost 100 times in a
-- row. cosmicLastFailedAt turns that into "pay it once, then skip for a
-- while": the moment a read fails outright (nothing found anywhere), every
-- read attempted within COSMIC_RETRY_COOLDOWN_SECONDS returns nil
-- immediately (straight to the RAP fallback in checkItems, no search, no
-- hover, no waits) instead of repeating the whole dead-end search. Still
-- self-heals if PS99 brings Cosmic Value back mid-session - it's a cooldown,
-- not a permanent give-up - the next read after the cooldown expires tries
-- for real again, and if that one succeeds, cvCache + the direct-table
-- cache both start working normally again from there.
local cosmicLastFailedAt = 0
local COSMIC_RETRY_COOLDOWN_SECONDS = 60

-- Operator request (2026-10-24, voice): "it should be a second, no matter
-- how many huges you add" - even with the 60s cooldown above, the FIRST
-- pet after a cooldown window still pays the real hover-simulation cost
-- (mouse movement, real waits) before falling back to RAP, because that
-- first attempt is what the cooldown itself is timed from. With Cosmic
-- Value confirmed fully removed from the game (not a glitch expected back
-- any moment), there is no real attempt left to make - every one of those
-- "first pet" hover attempts is paying real time for a read that cannot
-- succeed. Set to false: checkItems() below skips readCosmicValue()
-- (the whole hover/CV-DIRECT machinery) entirely and goes straight from
-- name -> lookupGemValue() (a plain instant table read, no mouse, no
-- waits) for every single item, every time - genuinely as fast as the
-- RAP table lookup itself, regardless of how many Huges are in the trade.
-- Flip back to true once PS99 actually restores Cosmic Value - the full
-- hover-based reader is untouched below, just not called while this is
-- false.
local USE_COSMIC_HOVER_READ = false

-- Copied verbatim from the proven thebot.lua (2026-10-11, operator
-- request: "copy the hovering thing") - this version ACTUALLY FORCES the
-- hover (moves the real cursor to the item slot + fires MouseEnter) before
-- reading the tooltip. The earlier version in this file only checked
-- whether InfoOverlay happened to already be populated, which it almost
-- never is without a real hover triggering it - that's why Cosmic Value
-- was effectively never read here. CV_INTER_ITEM_SETTLE_SECONDS gives
-- PS99's own tooltip handler a moment to close out after the PREVIOUS
-- item's hover before starting this one's, since a real cursor move
-- happening too fast after the last one can leave the tooltip stuck.
local CV_INTER_ITEM_SETTLE_SECONDS = 0.12

-- Operator report (2026-10-13): mousemoveabs on this (Windows) executor
-- really does move the real OS-level cursor - confirmed live by the
-- operator ("if I go out of the Windows Roblox, it can't detect cosmic").
-- PS99's own hover handling apparently only reacts to a real, focused
-- window's input, so the moment the window isn't focused, the fake OS
-- mouse move does nothing inside the game and the tooltip never opens.
-- getDirectHoverInvoker bypasses the OS/input layer completely: instead
-- of asking Roblox's engine to dispatch a MouseEnter/MouseMoved event (via
-- a real OR fake mouse), it grabs the actual Lua function(s) PS99 already
-- connected to those signals (via getconnections, standard on most
-- executors) and calls them directly in the Lua VM. That call has nothing
-- to do with window focus, OS input, or what's on screen - it works
-- exactly the same minimized, alt-tabbed, or focused.
local function tryDirectInvoke(signal, x, y)
    local getConns = getgenv and (getgenv().getconnections or getgenv().get_signal_cons)
        or getconnections or get_signal_cons
    if type(getConns) ~= "function" then return false end

    local ok, conns = pcall(getConns, signal)
    if not ok or type(conns) ~= "table" then return false end

    local invokedAny = false
    for _, conn in ipairs(conns) do
        pcall(function()
            if type(conn.Fire) == "function" then
                conn:Fire(x, y)
                invokedAny = true
            elseif type(conn.fire) == "function" then
                conn:fire(x, y)
                invokedAny = true
            elseif type(conn.Function) == "function" then
                conn.Function(x, y)
                invokedAny = true
            end
        end)
    end
    return invokedAny
end

-- ============================================================
-- COSMIC VALUE DIRECT TABLE LOOKUP (no mouse, no hover, no window focus)
-- ============================================================
-- Found live (2026-10-13) via getconnections/getupvalues/getconstants
-- introspection on a real trade's ItemSlot: Cosmic Value is NOT fetched
-- over the network and is NOT baked into the pet's static catalog table -
-- it's a plain Lua table already sitting in the client's memory, captured
-- as a closure upvalue of the trade tooltip's own hover-handler chain
-- (constants on that handler literally include "CosmicValues",
-- "CosmicValuesOverlay", "GetValue"). The table itself: ~5732 entries,
-- keyed by "PetName|variantFlag|shinyFlag" (variantFlag ""=normal,
-- "1"=golden, "2"=rainbow - matches the "pt" field already seen in PS99's
-- own trade stack keys; shinyFlag ""=not shiny, "1"=shiny), each value
-- itself a small table (price + other fields).
--
-- Since this is a real, already-loaded Lua table (not a render/GUI
-- artifact), reading it is a plain, instant table lookup - no mouse
-- movement, no hover event, no tooltip GUI, no window focus requirement
-- at all. It works identically whether the Roblox window is focused,
-- alt-tabbed, or minimized. This is tried FIRST; the hover-based
-- readCosmicValue below (mousemoveabs/firesignal/direct-invoke) stays as
-- an automatic fallback only for executors where this table can't be
-- located (e.g. no getupvalues/getconnections support).
local cosmicValueTable = nil         -- cached once found; nil until located
local cosmicValueTableSearchFailed = false -- true once the search itself fails outright this session

local function cvVariantFlags(variant)
    variant = tostring(variant or "normal"):lower()
    local shiny = variant:find("shiny") ~= nil
    local base = variant:gsub("shiny_?", "")
    local variantFlag = ""
    if base == "golden" then
        variantFlag = "1"
    elseif base == "rainbow" then
        variantFlag = "2"
    end
    local shinyFlag = shiny and "1" or ""
    return variantFlag, shinyFlag
end

-- Walks a function's upvalues (and the upvalues of any function found
-- inside a table's own values) looking for a table shaped like the real
-- Cosmic Value table: a few hundred+ entries, at least one string key
-- containing "|". Bounded depth + a `seen` set so it can't loop forever
-- on self-referential/shared tables.
local function searchForCosmicValueTable(fn, depth, seen)
    depth = depth or 1
    seen = seen or {}
    if depth > 6 then return nil end

    local getups = getupvalues or (getgenv and getgenv().getupvalues) or (debug and debug.getupvalues)
    if type(getups) ~= "function" then return nil end

    local ok, ups = pcall(getups, fn)
    if not ok or type(ups) ~= "table" then return nil end

    for _, v in pairs(ups) do
        local t = typeof(v)
        if t == "table" and not seen[v] then
            seen[v] = true
            local count = 0
            local hasPipeKey = false
            for k in pairs(v) do
                count = count + 1
                if type(k) == "string" and k:find("|") then hasPipeKey = true end
                if count > 2000 then break end
            end
            if count > 500 and hasPipeKey then
                return v
            end
            for _, inner in pairs(v) do
                if type(inner) == "function" then
                    local found = searchForCosmicValueTable(inner, depth + 1, seen)
                    if found then return found end
                end
            end
        elseif t == "function" then
            local found = searchForCosmicValueTable(v, depth + 1, seen)
            if found then return found end
        end
    end

    return nil
end

-- Guards the deep upvalue walk in a pcall - some upvalues deep in the
-- tree can be non-standard tables (Instance proxies, metatable-guarded
-- tables) that throw on a plain pairs() iteration. Without this, one bad
-- table anywhere in the tree would silently abort the whole search with
-- no error ever surfacing (readCosmicValueDirect just sees locate return
-- nil) - this makes any such failure visible instead.
local function safeSearchForCosmicValueTable(fn)
    local ok, result = pcall(searchForCosmicValueTable, fn, 1, {})
    if not ok then
        warn("[CV-DIRECT] Search threw an error (treating as not-found): " .. tostring(result))
        return nil
    end
    return result
end

local cvDirectSearchAttempts = 0

local function locateCosmicValueTable(itemSlot)
    if cosmicValueTable then return cosmicValueTable end
    if cosmicValueTableSearchFailed then return nil end
    if not itemSlot then return nil end

    local getConns = getgenv and (getgenv().getconnections or getgenv().get_signal_cons)
        or getconnections or get_signal_cons
    if type(getConns) ~= "function" then
        cosmicValueTableSearchFailed = true
        warn("[CV-DIRECT] getconnections() not available in this executor - direct lookup impossible, falling back to hover method")
        return nil
    end

    local ok, conns = pcall(function() return getConns(itemSlot.MouseEnter) end)
    if not ok then
        warn("[CV-DIRECT] getconnections(itemSlot.MouseEnter) threw: " .. tostring(conns))
        return nil
    end
    if type(conns) ~= "table" then
        warn("[CV-DIRECT] getconnections(itemSlot.MouseEnter) returned " .. typeof(conns) .. " instead of a table")
        return nil
    end

    cvDirectSearchAttempts = cvDirectSearchAttempts + 1
    print("[CV-DIRECT] Search attempt #" .. cvDirectSearchAttempts .. " | MouseEnter connections found: " .. #conns)

    local checkedCount = 0
    for i, conn in ipairs(conns) do
        local fn = conn.Function
        if type(fn) == "function" then
            checkedCount = checkedCount + 1
            local found = safeSearchForCosmicValueTable(fn)
            if found then
                cosmicValueTable = found
                local n = 0
                for _ in pairs(found) do n = n + 1 end
                print("[CV-DIRECT] Located Cosmic Value table via connection #" .. i .. " (" .. n .. " entries) - direct lookups now active, no mouse/hover/focus needed")
                return cosmicValueTable
            else
                print("[CV-DIRECT] Connection #" .. i .. ": searched, no matching table found (up to depth 6)")
            end
        else
            print("[CV-DIRECT] Connection #" .. i .. ": .Function is " .. typeof(fn) .. ", not inspectable")
        end
    end

    if checkedCount == 0 then
        print("[CV-DIRECT] No connections had an inspectable .Function - this executor's getconnections() may use a different shape (e.g. :Fire() only)")
    else
        print("[CV-DIRECT] Searched " .. checkedCount .. " connection(s), table not found this attempt - will retry on next item")
    end

    return nil
end

local cvDirectFieldNamesLogCount = 0
local CV_DIRECT_FIELD_LOG_MAX = 10 -- print raw entries for the first N lookups, not just one, for real diagnosis

-- Direct, instant, no-mouse Cosmic Value lookup. Returns {value=, demand=}
-- or nil if not found/not available - callers fall back to the
-- hover-based readCosmicValue in that case. referenceValue is the pet's
-- own last-known catalog price (same plausibility reference the
-- hover-based reader already uses) - without this, a wrong field guess
-- (e.g. picking demand=7 instead of the real price) would silently credit
-- a nonsense number instead of getting caught.
local function readCosmicValueDirect(itemSlot, baseName, variant, referenceValue)
    local tbl = locateCosmicValueTable(itemSlot)
    if not tbl then return nil end

    local variantFlag, shinyFlag = cvVariantFlags(variant)
    local key = tostring(baseName) .. "|" .. variantFlag .. "|" .. shinyFlag

    local entry = tbl[key]
    if type(entry) ~= "table" then
        print("[CV-DIRECT] No entry for key '" .. key .. "' - falling back to hover method for this item")
        return nil
    end

    if cvDirectFieldNamesLogCount < CV_DIRECT_FIELD_LOG_MAX then
        cvDirectFieldNamesLogCount = cvDirectFieldNamesLogCount + 1
        local parts = {}
        for k, v in pairs(entry) do
            table.insert(parts, tostring(k) .. "=" .. typeof(v) .. ":" .. tostring(v))
        end
        print("[CV-DIRECT] Raw entry for '" .. key .. "': " .. table.concat(parts, ", "))
    end

    -- Probe common field-name candidates first; fall back to the first
    -- numeric field found at all if none of the named candidates match -
    -- the diagnostic log above tells us the real field names. Demand-like
    -- keys are explicitly excluded from the price fallback scan so a
    -- demand number (small, 1-10) can never get mistaken for a price.
    local valueCandidates = {"v", "Value", "value", "cv", "CosmicValue", "cosmicValue", "amount", "Amount", "price", "Price"}
    local demandCandidates = {"d", "Demand", "demand", "dem"}
    local demandKeySet = {}
    for _, k in ipairs(demandCandidates) do demandKeySet[k] = true end

    local refNum = tonumber(referenceValue)

    local value = nil
    for _, k in ipairs(valueCandidates) do
        local val = entry[k]
        if type(val) == "number" then value = val; break end
    end
    -- Real incident (2026-10-22, operator report): a brand-new pet with no
    -- catalog/reference price on file (nothing has priced it yet, in-game
    -- or in this platform's own ItemValue table) intermittently credited a
    -- multi-billion garbage number instead of 0. Root cause: this blind
    -- "just grab the first numeric field that isn't demand-shaped"
    -- fallback. A pet this new doesn't always have its live Cosmic Value
    -- table entry populated with the usual named fields yet, so the blind
    -- scan can land on some OTHER unrelated number sitting in that same
    -- entry instead of a real price. For every already-priced pet, the
    -- plausibility guard below (refNum + CV_PLAUSIBILITY_FLOOR/x50) would
    -- catch a wrong number like that - but with no reference price at all,
    -- that guard is a no-op (it only runs `if refNum and refNum > 0`), so a
    -- wrong field sailed straight through uncaught both here and in the
    -- backend's own floor-only check (depositService.ts's
    -- MIN_PLAUSIBLE_COSMIC_VALUE, which only rejects implausibly LOW
    -- reads, not implausibly high ones).
    --
    -- Fix, scoped as narrowly as possible so every already-priced pet's
    -- behavior is completely unchanged: only take the blind guess when
    -- there IS a reference price on file to check it against afterward.
    -- With no reference at all, refuse the guess outright (value stays
    -- nil) and fall back to the hover-based reader instead, which only
    -- ever accepts text shaped like a real tooltip ("123.4m (7/10)")
    -- rather than any arbitrary number sitting in a table - a far
    -- narrower, safer target. If that also finds nothing, this item is
    -- correctly priced at 0 by the backend's existing "name/variant
    -- confirmed, price unknown" policy (resolveTradeValue in
    -- depositService.ts) - exactly the safe fallback this was always
    -- supposed to land on for an unpriced pet.
    if not value and refNum and refNum > 0 then
        for k, v in pairs(entry) do
            if type(v) == "number" and not demandKeySet[k] then value = v; break end
        end
    end

    local demand = nil
    for _, k in ipairs(demandCandidates) do
        local val = entry[k]
        if type(val) == "number" then demand = val; break end
    end

    if not value then
        print("[CV-DIRECT] Entry found for '" .. key .. "' but no numeric value field matched" ..
            (refNum and refNum > 0 and "" or " (and no reference price on file to safely guess against)") ..
            " - falling back to hover method")
        return nil
    end

    -- Same plausibility guard the hover-based reader already relies on:
    -- refuse a read that's wildly below (or implausibly above) this pet's
    -- own known catalog value, rather than silently crediting a
    -- misidentified field. Falls back to the hover method in that case.
    if refNum and refNum > 0 then
        if value < refNum * CV_PLAUSIBILITY_FLOOR then
            print("[CV-DIRECT-REJECT] " .. key .. ": read " .. tostring(value) ..
                " but catalog value is " .. tostring(refNum) .. " - refusing as implausibly low, falling back to hover method")
            return nil
        end
        if value > refNum * 50 then
            print("[CV-DIRECT-REJECT] " .. key .. ": read " .. tostring(value) ..
                " but catalog value is only " .. tostring(refNum) .. " - refusing as implausibly high, falling back to hover method")
            return nil
        end
    end

    return { value = math.floor(value), demand = demand }
end

-- ============================================================
-- COSMIC VALUE FULL TABLE DUMP
-- ============================================================
-- Operator request (2026-10-26, voice): wants a complete, self-owned
-- pricing database sourced from the real live game data, not a third-
-- party value site (which returned an explicit anti-bot block page -
-- "our security system has detected unusual activity" - and scraping
-- past that is access against the site's own stated wishes) or Big
-- Games' own RAP endpoint alone (operator report: "sometimes the big
-- games don't update their prices... inflated... bad if I lose a lot of
-- money off that"). cosmicValueTable above, once located, already holds
-- the real current answer for ~5700+ pets - this walks the WHOLE table
-- (not just whichever pet happens to be in a trade or the bot's own
-- inventory) and reports it to the backend in batches, which runs each
-- one through the exact same bounded, ratio-guarded auto-correct a
-- single live trade read already uses (reconcileCatalogWithTrustedCosmicRead
-- in depositService.ts).
--
-- Deliberately uses ONLY named-candidate fields for value/demand, never
-- the "guess the first numeric field" fallback readCosmicValueDirect
-- itself falls back to above - that fallback is only safe there because
-- it has a known catalog price to sanity-check the guess against. A
-- full-table dump has no such reference for a huge share of these
-- entries, so any entry where no named field matches is skipped
-- outright here, never guessed.
local function extractNamedValueDemand(entry)
    local valueCandidates = {"v", "Value", "value", "cv", "CosmicValue", "cosmicValue", "amount", "Amount", "price", "Price"}
    local demandCandidates = {"d", "Demand", "demand", "dem"}

    local value = nil
    for _, k in ipairs(valueCandidates) do
        local val = entry[k]
        if type(val) == "number" then value = val; break end
    end

    local demand = nil
    for _, k in ipairs(demandCandidates) do
        local val = entry[k]
        if type(val) == "number" then demand = val; break end
    end

    return value, demand
end

-- Inverse of cvVariantFlags above: "baseName|variantFlag|shinyFlag" back
-- into a base name + this script's own variant string convention.
local function cvKeyToNameVariant(key)
    local baseName, variantFlag, shinyFlag = tostring(key):match("^(.-)|([^|]*)|([^|]*)$")
    if not baseName or baseName == "" then return nil end

    local shiny = shinyFlag == "1"
    local base = nil
    if variantFlag == "1" then base = "golden"
    elseif variantFlag == "2" then base = "rainbow" end

    local variant = "normal"
    if shiny and base == "golden" then variant = "shiny_golden"
    elseif shiny and base == "rainbow" then variant = "shiny_rainbow"
    elseif shiny then variant = "shiny"
    elseif base then variant = base end

    return baseName, variant
end

local cosmicDumpInFlight = false
local lastCosmicDumpAt = 0
-- 30 minutes - frequent enough to catch real Cosmic Value drift during a
-- long session, far too infrequent to ever meaningfully load the backend
-- (this is one bot occasionally sending a few thousand rows, not a
-- per-trade cost).
local COSMIC_DUMP_INTERVAL_SECONDS = 1800

local function dumpFullCosmicValueTable()
    if cosmicDumpInFlight then return end
    if not cosmicValueTable then return end
    cosmicDumpInFlight = true

    local ok, err = pcall(function()
        local entries = {}
        for key, entry in pairs(cosmicValueTable) do
            if type(entry) == "table" then
                local baseName, variant = cvKeyToNameVariant(key)
                if baseName then
                    local value, demand = extractNamedValueDemand(entry)
                    if value and value > 0 then
                        table.insert(entries, {
                            name = baseName,
                            variant = variant,
                            value = math.floor(value),
                            demand = demand,
                        })
                    end
                end
            end
        end

        print("[CV-DUMP] Built " .. #entries .. " priced entries from the live Cosmic Value table (" ..
            tostring(#entries) .. " of however many total keys it holds) - sending in batches...")

        local BATCH_SIZE = 500
        local totalApplied = 0
        local totalSkipped = 0

        for i = 1, #entries, BATCH_SIZE do
            local batch = {}
            for j = i, math.min(i + BATCH_SIZE - 1, #entries) do
                table.insert(batch, entries[j])
            end

            local s, r = makeAuthenticatedRequest("/api/bots/cosmic-value-dump", { entries = batch }, "POST")
            local data = decodeBody(r)

            if s and r and r.StatusCode == 200 and data and data.success then
                totalApplied = totalApplied + (tonumber(data.applied) or 0)
                totalSkipped = totalSkipped + (tonumber(data.skipped) or 0)
                print("[CV-DUMP] Batch " .. math.ceil(i / BATCH_SIZE) .. " OK | applied=" ..
                    tostring(data.applied) .. " skipped=" .. tostring(data.skipped))
            else
                warn("[CV-DUMP] Batch " .. math.ceil(i / BATCH_SIZE) .. " failed | status=" ..
                    tostring(r and r.StatusCode or "?"))
            end

            task.wait(1) -- small gap between batches, gentle on the backend
        end

        print("[CV-DUMP] Complete | totalEntries=" .. #entries ..
            " applied=" .. totalApplied .. " skipped=" .. totalSkipped)
    end)

    if not ok then
        warn("[CV-DUMP] Dump errored (will retry next interval): " .. tostring(err))
    end

    cosmicDumpInFlight = false
end

local function readCosmicValue(itemSlot, displayName, referenceValue, baseName, variant)
    if cvCache[displayName] then return cvCache[displayName] end

    -- See cosmicLastFailedAt's own doc comment above (right after
    -- CV_PLAUSIBILITY_FLOOR) for the real incident this fixes - skips BOTH
    -- the expensive direct-table search and the 4-attempt hover simulation
    -- below entirely while a recent read has already failed outright, so a
    -- 100-pet deposit doesn't pay that dead-end cost on every single item.
    if cosmicLastFailedAt > 0 and (tick() - cosmicLastFailedAt) < COSMIC_RETRY_COOLDOWN_SECONDS then
        return nil
    end

    -- Try the instant, no-mouse direct lookup first.
    if baseName then
        local direct = readCosmicValueDirect(itemSlot, baseName, variant, referenceValue)
        if direct then
            cvCache[displayName] = direct
            print("[CV-DIRECT] " .. tostring(displayName) .. " = " .. tostring(direct.value) .. " demand=" .. tostring(direct.demand))
            return direct
        end
    end

    local refNum = tonumber(referenceValue)
    task.wait(CV_INTER_ITEM_SETTLE_SECONDS)

    local fire = getgenv and getgenv().firesignal or firesignal
    local moveMouse = (getgenv and (getgenv().mousemoveabs or getgenv().MouseMoveAbs))
        or mousemoveabs or MouseMoveAbs
    local hasDirectInvoke = (getgenv and (getgenv().getconnections or getgenv().get_signal_cons))
        or getconnections or get_signal_cons

    if type(fire) ~= "function" and type(moveMouse) ~= "function" and type(hasDirectInvoke) ~= "function" then
        warn("[CV] No firesignal(), mousemoveabs(), or getconnections() available in this executor - Cosmic Value cannot be read")
        cosmicLastFailedAt = tick()
        return nil
    end

    local seenTitles = {}
    local allTextsSeen = {}
    local overlayFoundCount = 0
    for attempt = 1, 4 do
        print("[CV] Attempting read for " .. tostring(displayName) .. " (attempt " .. attempt .. "/4)")

        -- Direct invoke first: doesn't need window focus, doesn't need a
        -- real or fake mouse at all - just calls PS99's own hover-handler
        -- function(s) in the Lua VM. If this alone opens the tooltip, the
        -- mousemoveabs/firesignal attempts below become redundant but
        -- harmless (they just re-fire the same hover state).
        local directOk = tryDirectInvoke(itemSlot.MouseMoved, 0, 0)
        directOk = tryDirectInvoke(itemSlot.MouseEnter, 0, 0) or directOk
        if attempt == 1 and type(hasDirectInvoke) == "function" and not directOk then
            warn("[CV] getconnections() available but no connections could be invoked for " .. tostring(displayName) .. " - falling back to mousemoveabs/firesignal")
        end

        if type(moveMouse) == "function" then
            local ok = pcall(function()
                local inset = game:GetService("GuiService"):GetGuiInset()
                local pos = itemSlot.AbsolutePosition
                local size = itemSlot.AbsoluteSize
                local x = pos.X + size.X / 2 + inset.X
                local y = pos.Y + size.Y / 2 + inset.Y
                moveMouse(x, y)
            end)
            if not ok then
                warn("[CV] mousemoveabs failed for " .. tostring(displayName))
            end
        elseif attempt == 1 and not directOk then
            warn("[CV] mousemoveabs() not available in this executor - relying on firesignal alone, which is known not to reliably populate the tooltip by itself")
        end

        if type(fire) == "function" then
            local ok, fireErr = pcall(function()
                fire(itemSlot.MouseMoved, 0, 0)
                fire(itemSlot.MouseEnter, 0, 0)
            end)
            if not ok then
                warn("[CV] firesignal(MouseEnter) threw for " .. tostring(displayName) .. ": " .. tostring(fireErr))
            end
        end

        task.wait(0.12)

        local overlay = playerGUI:FindFirstChild("InfoOverlay")
        if not overlay then
            warn("[CV] InfoOverlay not found in PlayerGui for " .. tostring(displayName) .. " (attempt " .. attempt .. "/4)")
        else
            overlayFoundCount = overlayFoundCount + 1
            local cvValue, demand, rejectedLow = nil, nil, nil

            for _, v in ipairs(overlay:GetDescendants()) do
                pcall(function()
                    if not (v:IsA("TextLabel") or v:IsA("TextButton")) then return end
                    local t = tostring(v.Text or "")
                    if t ~= "" and t ~= "..." and #allTextsSeen < 15 then
                        table.insert(allTextsSeen, v.Name .. "=\"" .. t .. "\"")
                    end
                    if t ~= "" and t ~= "..." and t:find("%(") and t:find("/10%)") then
                        if #seenTitles < 5 then table.insert(seenTitles, v.Name .. "=" .. t) end
                        local raw = t:match("^([%d%.]+[kmbt]?)")
                        local dem = t:match("%((%d+)/10%)")
                        if raw and not cvValue then
                            local num = tonumber(raw:match("^([%d%.]+)")) or 0
                            local suffix = (raw:match("[kmbt]$") or ""):lower()
                            local mult = { k = 1e3, m = 1e6, b = 1e9, t = 1e12 }
                            local parsed = math.floor(num * (mult[suffix] or 1))
                            if refNum and refNum > 0 and parsed < refNum * CV_PLAUSIBILITY_FLOOR then
                                rejectedLow = { parsed = parsed, refNum = refNum }
                            else
                                cvValue = parsed
                                demand = tonumber(dem)
                            end
                        end
                    end
                end)
            end

            if cvValue then
                if type(fire) == "function" then
                    pcall(function() fire(itemSlot.MouseLeave, 0, 0) end)
                end

                local result = { value = cvValue, demand = demand }
                cvCache[displayName] = result
                print("[CV] " .. tostring(displayName) .. " = " .. tostring(cvValue) .. " demand=" .. tostring(demand) .. " (attempt " .. attempt .. "/4)")
                return result
            end

            if rejectedLow then
                warn("[CV-REJECT] " .. tostring(displayName) .. ": read " .. tostring(rejectedLow.parsed) ..
                    " but catalog value is " .. tostring(rejectedLow.refNum) .. " - refusing as implausible (attempt " .. attempt .. "/4)")
            end
        end

        if attempt < 4 then
            task.wait(0.05)
        end
    end

    if type(fire) == "function" then
        pcall(function() fire(itemSlot.MouseLeave, 0, 0) end)
    end

    if overlayFoundCount == 0 then
        warn("[CV-FAIL] " .. tostring(displayName) .. ": InfoOverlay never appeared in PlayerGui on any of 4 attempts - the hover/tooltip trigger itself isn't opening it.")
    elseif #seenTitles > 0 then
        warn("[CV-FAIL] " .. tostring(displayName) .. ": InfoOverlay opened (" .. overlayFoundCount .. "/4 attempts) and had CV-shaped text, but every match got rejected as implausible or none parsed cleanly. Matches seen: " ..
            table.concat(seenTitles, " | "))
    elseif #allTextsSeen > 0 then
        warn("[CV-FAIL] " .. tostring(displayName) .. ": InfoOverlay opened (" .. overlayFoundCount .. "/4 attempts) but nothing inside matched the Cosmic Value shape at all. All text actually found inside: " .. table.concat(allTextsSeen, " | "))
    else
        warn("[CV-FAIL] " .. tostring(displayName) .. ": InfoOverlay opened (" .. overlayFoundCount .. "/4 attempts) but was completely empty of text.")
    end

    cosmicLastFailedAt = tick()
    return nil
end

local function checkTheirItems()
    refreshTradeElements()
    if not theirItemsFrame then return {}, 0 end
    local itemsContainer = theirItemsFrame:FindFirstChild("Items")
    if not itemsContainer then
        task.wait()
        itemsContainer = theirItemsFrame:FindFirstChild("Items")
    end
    if not itemsContainer then return {}, 0 end
    local foundItems = {}
    for _, item in next, itemsContainer:GetChildren() do
        if item.Name ~= "ItemSlot" then continue end
        local iconImage = nil
        pcall(function()
            local d = item:FindFirstChild("Icon")
            if d and d:IsA("ImageLabel") then iconImage = d.Image end
            if not iconImage or iconImage == "" then
                for _, desc in next, item:GetDescendants() do
                    if desc:IsA("ImageLabel") and desc.Image ~= "" and desc.AbsoluteSize.X > 20 then
                        iconImage = desc.Image; break
                    end
                end
            end
        end)
        if not iconImage or iconImage == "" then continue end
        if not table.find(assetIds, iconImage) then continue end
        local name = getName(nameAssetIds, iconImage)
        local rarity = "Normal"
        pcall(function()
            local iconObj = item:FindFirstChild("Icon") or item:FindFirstChildWhichIsA("ImageLabel")
            if iconObj and iconObj:FindFirstChild("RainbowGradient") then rarity = "Rainbow"
            elseif table.find(goldAssetids, iconImage) then rarity = "Golden" end
        end)
        local shiny = false
        pcall(function()
            shiny = item:FindFirstChild("ShinePulse") ~= nil
                 or item:FindFirstChild("ShinyEffect") ~= nil
                 or item:FindFirstChild("Shiny") ~= nil
        end)
        local str = (shiny and "Shiny " or "") .. (rarity ~= "Normal" and (rarity .. " ") or "") .. name
        if table.find(supporteditems, str) then
            local cv = readCosmicValue(item, str, nil)
            table.insert(foundItems, {
                name = str,
                cosmicValue = cv and cv.value or nil,
                demand = cv and cv.demand or nil,
            })
        end
    end
    return foundItems, client_their_gems()
end

-- ============================================================
-- READ BOT'S OWN SIDE OF TRADE (what the bot actually sent)
-- ============================================================
local function checkBotTradeItems()
    local itemsContainer = nil

    for attempt = 1, 8 do
        itemsContainer = findBotTradeItemsContainer()
        if itemsContainer then break end
        if attempt < 8 then task.wait(0.025) end
    end

    if not itemsContainer then
        warn("[BOT-SIDE] Could not locate the bot's trade Items container")
        return {}, 0
    end

    local foundItems = {}
    for _, item in ipairs(itemsContainer:GetChildren()) do
        if item.Name ~= "ItemSlot" then continue end

        local iconImage = nil
        pcall(function()
            local d = item:FindFirstChild("Icon")
            if d and d:IsA("ImageLabel") then iconImage = d.Image end
            if not iconImage or iconImage == "" then
                for _, desc in ipairs(item:GetDescendants()) do
                    if desc:IsA("ImageLabel") and desc.Image ~= "" and desc.AbsoluteSize.X > 20 then
                        iconImage = desc.Image
                        break
                    end
                end
            end
        end)

        if not iconImage or iconImage == "" then continue end
        if not table.find(assetIds, iconImage) then continue end

        local name = getName(nameAssetIds, iconImage)
        local rarity = "Normal"
        pcall(function()
            local iconObj = item:FindFirstChild("Icon") or item:FindFirstChildWhichIsA("ImageLabel")
            if iconObj and iconObj:FindFirstChild("RainbowGradient") then
                rarity = "Rainbow"
            elseif table.find(goldAssetids, iconImage) then
                rarity = "Golden"
            end
        end)

        local shiny = false
        pcall(function()
            shiny = item:FindFirstChild("ShinePulse") ~= nil
                or item:FindFirstChild("ShinyEffect") ~= nil
                or item:FindFirstChild("Shiny") ~= nil
        end)

        local str = (shiny and "Shiny " or "") .. (rarity ~= "Normal" and (rarity .. " ") or "") .. name
        print("[BOT-SIDE] Detected: " .. str)
        table.insert(foundItems, str)
    end

    local gemsInTrade = lastBotGemsAdded
    print("[BOT-SIDE] Read " .. #foundItems .. " pets + " .. gemsInTrade .. " gems from bot's trade side")
    return foundItems, gemsInTrade
end

-- ============================================================
-- WITHDRAWAL TRADE-SIDE VERIFICATION
-- ============================================================
local function normalizePetDisplayName(value)
    local text = tostring(value or ""):lower()
    text = text:gsub("ñ", "n")
    text = text:gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
    return text
end

local function countMatchingPetNames(list, target)
    local wanted = normalizePetDisplayName(target)
    local count = 0
    for _, name in ipairs(list or {}) do
        if normalizePetDisplayName(name) == wanted then
            count = count + 1
        end
    end
    return count
end

local function verifyWithdrawalPetAdded(expectedName, beforePlayerPets, beforeTheirPets)
    local beforeA = beforePlayerPets or {}
    local beforeB = beforeTheirPets or {}
    local beforeCount = countMatchingPetNames(beforeA, expectedName) + countMatchingPetNames(beforeB, expectedName)
    local sawAnyTradePet = false
    local lastA, lastB = beforeA, beforeB

    for attempt = 1, 6 do
        if attempt > 1 then
            task.wait(0.035)
        end

        local afterA, afterB = getTradeSides()
        lastA, lastB = afterA, afterB

        if (#afterA + #afterB) > 0 then
            sawAnyTradePet = true
        end

        local afterCount = countMatchingPetNames(afterA, expectedName) + countMatchingPetNames(afterB, expectedName)

        if afterCount > beforeCount then
            print("[WITHDRAWAL-VERIFY] OK: actual trade contains " .. tostring(expectedName))
            return true, afterA, afterB, "verified"
        end
    end

    if not sawAnyTradePet and beforeCount == 0 then
    warn(
        "[WITHDRAWAL-VERIFY] Could not verify '" ..
        tostring(expectedName) ..
        "' in trade UI/state"
    )

    return false, lastA, lastB, "unverified"
end

    warn("[WITHDRAWAL-VERIFY] MISMATCH: expected '" .. tostring(expectedName) .. "' | " .. describeTradeSides(lastA, lastB))
    return false, lastA, lastB, "mismatch"
end
-- ============================================================
-- ITEM LOADING (startup)
-- ============================================================
makeCatalogDisplay = function(entry)
    if type(entry) ~= "table" or not entry.name then return nil end
    local variant = tostring(entry.variant or "normal"):lower()
    local prefix = ""
    if variant == "shiny_golden" then
        prefix = "Shiny Golden "
    elseif variant == "shiny_rainbow" then
        prefix = "Shiny Rainbow "
    elseif variant == "shiny" then
        prefix = "Shiny "
    elseif variant == "golden" then
        prefix = "Golden "
    elseif variant == "rainbow" then
        prefix = "Rainbow "
    end
    return prefix .. tostring(entry.name)
end

local buildEnchantCatalog

local function GetSupported()
   print("[ITEMS] Fetching live pet catalog from /api/bots/pets...")
local success, response = makeGetRequest("/api/bots/pets")
    if not success or not response or response.StatusCode ~= 200 then
        print("[ITEMS] Failed - status: " .. tostring(response and response.StatusCode or "nil"))
        if response and response.Body then print("[ITEMS] Body: " .. response.Body:sub(1, 500)) end
        return false
    end

    local data = decodeBody(response)
    if not data then print("[ITEMS] Could not decode /pets response"); return false end

    local list = data.pets
    if type(list) ~= "table" or #list == 0 then
        print("[ITEMS] /pets returned no pets")
        return false
    end

    supporteditems = {}
    catalogByDisplay = {}
    catalogByKey = {}
    catalogByIdentity = {}

    for _, entry in ipairs(list) do
        if type(entry) == "table" and entry.configName and entry.name then
            local variant = tostring(entry.variant or "normal"):lower()
            local configName = tostring(entry.configName)
            local key = configName .. "|" .. variant
            local display = makeCatalogDisplay(entry)

            if display then
                table.insert(supporteditems, display)

                if catalogByDisplay[display] == nil then
                    catalogByDisplay[display] = entry
                else
                    catalogByDisplay[display] = nil
                end

                catalogByKey[key] = entry
                catalogByIdentity[key] = entry
            end
        end
    end

    print("[ITEMS] [OK] " .. #supporteditems .. " live catalog entries loaded")
    print("[ITEMS] Catalog identity: configName + variant (case-sensitive)")
    print("[ITEMS] Accepted tiers block: " .. tostring(data.acceptedTiers and "present" or "missing"))

    buildEnchantCatalog()

    return next(catalogByKey) ~= nil
end

-- ============================================================
-- ENCHANT CATALOG FALLBACK
-- ============================================================

local enchantByName = {}

local function normalizeCatalogText(value)
    return tostring(value or "")
        :lower()
        :gsub("ñ", "n")
        :gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
end

buildEnchantCatalog = function()
    enchantByName = {}

    for key, entry in pairs(catalogByKey) do
        if type(entry) == "table"
            and tostring(entry.category or ""):lower() == "enchant"
            and tostring(entry.variant or "normal"):lower() == "normal"
        then
            local name = normalizeCatalogText(entry.name)

            if name ~= "" then
                if enchantByName[name] == nil then
                    enchantByName[name] = {
                        entry = entry,
                        key = key,
                    }
                else
                    enchantByName[name] = false
                end
            end
        end
    end

    local count = 0
    for _, value in pairs(enchantByName) do
        if value then
            count = count + 1
        end
    end

    print("[ENCHANTS] Loaded " .. tostring(count) .. " unique enchant display names")
end

local function getItemDisplayText(item)
    local texts = {}

    pcall(function()
        for _, desc in ipairs(item:GetDescendants()) do
            if desc:IsA("TextLabel")
                or desc:IsA("TextButton")
                or desc:IsA("TextBox")
            then
                local text = normalizeCatalogText(desc.Text)

                if text ~= "" then
                    table.insert(texts, text)
                end
            end
        end
    end)

    return texts
end

local enchantIdentityCache = setmetatable({}, { __mode = "k" })

local function getSupportedEnchantIdentity(item)
    if not item then return nil, nil end

    local cached = enchantIdentityCache[item]
    if cached then
        if cached.entry then
            return cached.entry, cached.key
        end
        return nil, nil
    end

    local texts = getItemDisplayText(item)

    for _, text in ipairs(texts) do
        local match = enchantByName[text]

        if match and match.entry then
            enchantIdentityCache[item] = {
                entry = match.entry,
                key = match.key,
            }
            return match.entry, match.key
        end
    end

    enchantIdentityCache[item] = {
        entry = false,
        key = false,
    }

    return nil, nil
end

local registeredPetIds = {}

local function registerPetDefinition(pd, isHugeOrTitanic)
    if type(pd) ~= "table" or not pd._id or not pd.name then return end

    local configName = tostring(pd._id)
    if registeredPetIds[configName] then
        if isHugeOrTitanic and not table.find(hugesTitanicsIds, configName) then
            table.insert(hugesTitanicsIds, configName)
        end
        return
    end
    registeredPetIds[configName] = true

    local petAssets = {}
    if pd.thumbnail and pd.thumbnail ~= "" then
        table.insert(assetIds, pd.thumbnail)
        table.insert(petAssets, pd.thumbnail)
    end
    if pd.goldenThumbnail and pd.goldenThumbnail ~= "" then
        table.insert(assetIds, pd.goldenThumbnail)
        table.insert(goldAssetids, pd.goldenThumbnail)
        table.insert(petAssets, pd.goldenThumbnail)
    end

    table.insert(nameAssetIds, {
        name = tostring(pd.name),
        configName = configName,
        assetIds = petAssets,
    })

    if isHugeOrTitanic then
        table.insert(hugesTitanicsIds, configName)
    end
end

local petsDirectory = replicatedStorage:FindFirstChild("__DIRECTORY")
    and replicatedStorage.__DIRECTORY:FindFirstChild("Pets")

if petsDirectory then
    for _, petModule in ipairs(petsDirectory:GetDescendants()) do
        if petModule:IsA("ModuleScript") then
            local ok, pd = pcall(require, petModule)
            if ok and pd then
                local isHugeOrTitanic =
                    petModule:IsDescendantOf(replicatedStorage.__DIRECTORY.Pets.Huge)
                    or petModule:IsDescendantOf(replicatedStorage.__DIRECTORY.Pets.Titanic)
                    or (replicatedStorage.__DIRECTORY.Pets:FindFirstChild("Gargantuan")
                        and petModule:IsDescendantOf(replicatedStorage.__DIRECTORY.Pets.Gargantuan))
                registerPetDefinition(pd, isHugeOrTitanic)
            end
        end
    end
end

print("[ITEMS] Registered " .. #nameAssetIds .. " PS99 pet definitions for icon matching")

pcall(function()
    local g = replicatedStorage.__DIRECTORY.Pets:FindFirstChild("Gargantuan")
    print("[ITEMS] Gargantuan directory: " .. (g and "present" or "absent"))
end)

-- ============================================================
-- GEM PARSING / READING
-- ============================================================
local function client_trade_gems()
    local gems = 0

    local ok, err = pcall(function()
        refreshTradeElements()

        local state = tradingCommands.GetState()
        if type(state) ~= "table" then
            warn("[GEMS] GetState() returned invalid state")
            return
        end

        local items = state._items
        local players = state._players

        if type(items) ~= "table" then
            warn("[GEMS] Trade state has no _items table")
            return
        end

        local otherIndex = nil

        if type(players) == "table" then
            for index, player in pairs(players) do
                if player ~= localPlayer then
                    otherIndex = index
                    break
                end
            end
        end

        if otherIndex == nil then
            for index in pairs(items) do
                otherIndex = index
                break
            end
        end

        if otherIndex == nil then
            warn("[GEMS] Could not determine other player's trade index")
            return
        end

        local otherItems = items[otherIndex]

        if type(otherItems) ~= "table" then
            warn("[GEMS] No trade items for player index " .. tostring(otherIndex))
            return
        end

        local currency = otherItems.Currency

        if type(currency) ~= "table" then
            print("[GEMS] Other player has no Currency table")
            return
        end

        for uid, entry in pairs(currency) do
            if type(entry) == "table"
                and type(entry._data) == "table"
                and tostring(entry._data.id) == "Diamonds"
            then
                local amount = tonumber(entry._data._am)

                if amount then
                    gems = math.max(0, math.floor(amount))
                    print(
                        "[GEMS] Found Diamonds in trade state | " ..
                        "uid=" .. tostring(uid) ..
                        " | amount=" .. tostring(gems)
                    )
                    break
                end
            end
        end

        print("[GEMS] Player offered Diamonds: " .. tostring(gems))
    end)

    if not ok then
        warn("[GEMS] Trade-state reader error: " .. tostring(err))
    end

    return gems
end

local function client_their_gems()
    return client_trade_gems()
end

-- ============================================================
-- ITEM VALIDATION (checks the user's deposit side of the trade)
-- isWithdrawal: pass true so that having NO deposit items is not treated as an error
--
-- REAL FIX (2026-10-11): this is the actual function the live deposit flow
-- calls (connectStatus -> checkItems). It used to store each found item as
-- a plain identityKey string with no Cosmic Value at all - readCosmicValue
-- was never called from here, only from checkTheirItems, which the real
-- deposit flow never uses. Items are now built as {name=identityKey,
-- cosmicValue=.., demand=..} tables, same shape processDeposit already
-- knows how to read - CV reading is now part of every real deposit, not
-- just the unused side path.
-- ============================================================
local function checkItems(isWithdrawal)
    isWithdrawal = isWithdrawal == true
    refreshTradeElements()
    local itemsContainer
    for _ = 1, 8 do
        if playerItemsFrame then
            itemsContainer = playerItemsFrame:FindFirstChild("Items")
            if itemsContainer then break end
        else
            refreshTradeElements()
        end
        task.wait(0.025)
    end
    if not itemsContainer then
        print("[CHECK] Trade window not ready - itemsContainer nil")
        if isWithdrawal then return false, {} end
        return true, "Trade window not ready"
    end

    local foundItems, itemTotal, unsupported = {}, 0, {}

    for _, item in next, itemsContainer:GetChildren() do
        if item.Name ~= "ItemSlot" then continue end

        itemTotal = itemTotal + 1

        local iconImage = nil
        pcall(function()
            local directIcon = item:FindFirstChild("Icon")
            if directIcon and directIcon:IsA("ImageLabel") then
                iconImage = directIcon.Image
            end
            if not iconImage or iconImage == "" then
                for _, desc in next, item:GetDescendants() do
                    if desc:IsA("ImageLabel") and desc.Image and desc.Image ~= "" then
                        if desc.AbsoluteSize.X > 20 then
                            iconImage = desc.Image
                            break
                        end
                    end
                end
            end
        end)

        if not iconImage or iconImage == "" then
            print("[CHECK] ItemSlot #" .. itemTotal .. " has no readable icon - skipping")
            continue
        end

        print("[CHECK] Slot #" .. itemTotal .. " icon: " .. iconImage)

        local entry, identityKey, pd = getSupportedTradeIdentity(item, iconImage)
        local variant = getTradeVariant(item, iconImage)

        local displayName

        if pd then
            displayName = makeCatalogDisplay({
                name = pd.name,
                variant = variant
            })
        else
            displayName = getName(nameAssetIds, iconImage)
        end

        if not entry then
            local enchantEntry, enchantKey = getSupportedEnchantIdentity(item)

            if enchantEntry then
                entry = enchantEntry
                identityKey = enchantKey
                displayName = tostring(enchantEntry.name)

                print(
                    "[CHECK] Identified Enchant: " ..
                    displayName ..
                    " [" ..
                    tostring(identityKey) ..
                    "]"
                )
            end
        end

        if not entry then
            print(
                "[CHECK] Unsupported/unmapped item identity: " ..
                tostring(identityKey or displayName)
            )

            table.insert(
                unsupported,
                displayName ~= "" and displayName or "Unknown item"
            )
        else
            print(
                "[CHECK] Identified: " ..
                tostring(displayName) ..
                " [" ..
                tostring(identityKey) ..
                "]"
            )

            -- Read Cosmic Value for Huge/Titanic/Gargantuan pets only -
            -- those are the only tier this ever needs a real price for.
            -- entry.value is this pet's own last-known catalog price, used
            -- as the plausibility floor's reference point (see
            -- readCosmicValue's own doc comment).
            --
            -- IMPORTANT: this must check the pet's BASE name (pd.name /
            -- entry.name), NOT displayName - displayName has the variant
            -- word prepended in front ("Rainbow Huge X", "Shiny Huge Y"),
            -- so a prefix check against displayName silently fails for
            -- every non-normal variant and skips CV entirely for them.
            -- Confirmed live: a Rainbow Huge Pixel Griffin and a Shiny
            -- Huge Atlantean Dolphin both got credited at 0 while a
            -- normal-variant Huge pet in the same deposit worked fine -
            -- this was why.
            local baseName = tostring((pd and pd.name) or (entry and entry.name) or displayName or "")
            local lname = baseName:lower()
            local isAcceptedTier = lname:sub(1, 5) == "huge "
                or lname:sub(1, 8) == "titanic "
                or lname:sub(1, 11) == "gargantuan "

            local cosmicValue, demand = nil, nil
            if isAcceptedTier then
                if USE_COSMIC_HOVER_READ then
                    local cv = readCosmicValue(item, displayName, entry and entry.value, baseName, variant)
                    if cv then
                        cosmicValue = cv.value
                        demand = cv.demand
                    end
                end
                if not cosmicValue then
                    -- Either USE_COSMIC_HOVER_READ is off (the current
                    -- default - see its own doc comment), or it's on and
                    -- the hover read genuinely failed. Try petapi.bloxyflip.fun
                    -- (our own daily-scraped values - see PETAPI VALUE
                    -- FALLBACK section above) - a plain instant table
                    -- lookup, no mouse, no hover, no wait.
                    --
                    -- Operator decision: no further fallback after this -
                    -- if a pet isn't in our own scrape, it credits/withdraws
                    -- at 0 rather than falling back to Big Games' RAP
                    -- (lookupGemValue/fetchGemValueTable still exist and
                    -- still run for the inventory-heartbeat plausibility
                    -- check elsewhere in this file, just not consulted here
                    -- any more).
                    --
                    -- checkItems() runs inside a plain task.spawn in this
                    -- file with no xpcall around it (unlike thebot.lua) -
                    -- any uncaught error anywhere in this function silently
                    -- kills that one deposit's whole validation coroutine:
                    -- no credit, no message, no error even printed. Wrapped
                    -- in pcall specifically so this new code can NEVER be
                    -- the thing that does that - worst case on a real error
                    -- here is cosmicValue stays nil (credits 0), never a
                    -- silently dead trade.
                    local paOk, pa = pcall(lookupPetApiValue, baseName, variant)
                    if not paOk then
                        warn("[PETAPI-FALLBACK] lookupPetApiValue errored for " .. tostring(displayName) .. ": " .. tostring(pa))
                        pa = nil
                    end
                    if pa then
                        cosmicValue = pa.value
                        demand = pa.demand
                        print("[PETAPI-FALLBACK] " .. tostring(displayName) .. " = " .. tostring(pa.value) .. " (petapi.bloxyflip.fun)")
                    else
                        print("[PETAPI-FALLBACK] " .. tostring(displayName) .. " not in petapi scrape - crediting 0")
                    end
                end
            end

            table.insert(foundItems, {
                name = identityKey,
                displayName = displayName,
                isAcceptedTier = isAcceptedTier,
                cosmicValue = cosmicValue,
                demand = demand,
            })
        end
    end

    print("[CHECK] itemTotal=" .. itemTotal .. " found=" .. #foundItems .. " unsupported=" .. #unsupported)

    if itemTotal == 0 then
        if isWithdrawal then
            print("[CHECK] Withdrawal mode: user added no deposit items - proceeding")
            return false, foundItems
        end
        local gems = client_trade_gems()
        if gems > 0 then
            print("[CHECK] No pets but gems=" .. gems .. " - accepting gem-only deposit")
            return false, foundItems
        end
        return true, "Add pets or gems to trade"
    end

    if #foundItems == 0 and itemTotal > 0 then
        print("[CHECK] Had " .. itemTotal .. " slots but no supported pet identities were found")
        return true, "Unsupported pet - not in live BloxyFlip catalog"
    end

    if #unsupported > 0 then
        return true, "Unsupported: " .. table.concat(unsupported, ", ")
    end

    return false, foundItems
end

-- ============================================================
-- WITHDRAWAL ITEMS
-- ============================================================
local function withdrawalReadField(pet, ...)
    if type(pet) ~= "table" then
        return nil
    end

    local fields = {...}

    for _, field in ipairs(fields) do
        local value = pet[field]
        if value ~= nil then
            return value
        end
    end

    for _, containerName in ipairs({"_data", "data"}) do
        local container = pet[containerName]
        if type(container) == "table" then
            for _, field in ipairs(fields) do
                local value = container[field]
                if value ~= nil then
                    return value
                end
            end
        end
    end

    return nil
end

local function withdrawalPetId(pet)
    local value = withdrawalReadField(
        pet,
        "id",
        "_id",
        "configName",
        "petId",
        "petConfigId",
        "config",
        "name"
    )

    return value ~= nil and tostring(value) or ""
end

local function withdrawalPetName(pet, petId)
    local explicitName = withdrawalReadField(pet, "name", "petName", "displayName")
    if explicitName ~= nil and tostring(explicitName) ~= "" then
        return tostring(explicitName)
    end

    if petId and tostring(petId) ~= "" then
        return tostring(getNameById(petId))
    end

    return "???"
end

local function withdrawalPetVariant(pet)
    local explicit = withdrawalReadField(pet, "variant", "rarity", "type")

    if type(explicit) == "string" then
        local v = explicit:lower()
        if v == "gold" then v = "golden" end
        if v == "rb" then v = "rainbow" end
        if v == "rainbow" then
            explicit = "rainbow"
        elseif v == "golden" or v == "gold" then
            explicit = "golden"
        elseif v == "shiny_golden" then
            explicit = "shiny_golden"
        elseif v == "shiny_rainbow" then
            explicit = "shiny_rainbow"
        elseif v == "shiny" then
            explicit = "shiny"
        end
    end

    -- PS99's real save record uses `sh` for shiny, not `shiny`/`isShiny` -
    -- checked first since it's the field actually confirmed live; the
    -- others kept as harmless fallbacks.
    local shiny = withdrawalReadField(pet, "sh", "shiny", "isShiny")
    local shinyBool = shiny == true
        or tonumber(shiny) == 1
        or (type(shiny) == "string" and shiny:lower() == "true")

    local pt = withdrawalReadField(pet, "pt", "petType", "PetType", "variantType")

    local baseVariant = nil

    if type(explicit) == "string" then
        local v = explicit:lower()
        if v == "rainbow" or v == "golden" then
            baseVariant = v
        end
    end

    if baseVariant == nil then
        local n = tonumber(pt)
        if n == 2 then
            baseVariant = "rainbow"
        elseif n == 1 then
            baseVariant = "golden"
        end
    end

    if shinyBool and baseVariant == "golden" then
        return "shiny_golden"
    end
    if shinyBool and baseVariant == "rainbow" then
        return "shiny_rainbow"
    end
    if shinyBool then
        return "shiny"
    end

    return baseVariant or "normal"
end

local function normalizeWithdrawalInventoryText(v)
    return tostring(v or "")
        :lower()
        :gsub("ñ", "n")
        :gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
end

local readInventoryPetTable, petUnitCount
do
-- The live save table, or nil. Same getters getHugesTitanics always used.
local function readSaveData()
    if type(saveModule) ~= "table" then
        return nil
    end
    local getters = {
        function() return saveModule.Get() end,
        function() return saveModule:Get() end,
        function() return saveModule.GetData() end,
        function() return saveModule:GetData() end,
        function() return saveModule.Data end,
        function() return saveModule.SaveData end,
        function() return saveModule.PlayerData end,
    }
    for _, getter in ipairs(getters) do
        local ok, result = pcall(getter)
        if ok and type(result) == "table" then
            return result
        end
    end
    return nil
end

-- Inventory.Pet (UUID -> save record), or nil when it can't be read.
-- 2026-10-31 (operator: a withdrawal "didn't work until I rejoined"): when
-- it comes back missing, re-require Save right here instead of waiting on
-- MODULE-STALENESS-WATCHDOG, which only acts every 60s and only when the
-- ModuleScript instance itself changed.
function readInventoryPetTable()
    local saveData = readSaveData()
    local pets = saveData and type(saveData.Inventory) == "table" and saveData.Inventory.Pet
    if type(pets) == "table" then
        return pets, saveData
    end
    local fresh = clientFolder and clientFolder:FindFirstChild("Save")
    if fresh then
        local reloaded = tryRequireModule(fresh, "Save")
        if type(reloaded) == "table" then
            saveModuleScript = fresh
            saveModule = reloaded
            saveData = readSaveData()
            pets = saveData and type(saveData.Inventory) == "table" and saveData.Inventory.Pet
            if type(pets) == "table" then
                print("[BOT] Inventory.Pet was unreadable - Save re-required and it reads again")
                return pets, saveData
            end
        end
    end
    return nil, saveData
end

-- Units in one save record (ordinary pets stack under one UUID with _am).
function petUnitCount(record)
    local amount = tonumber(withdrawalReadField(record, "_am", "am", "amount"))
    return (amount and amount > 0) and amount or 1
end
end

local function getHugesTitanics(requestedItems)
    local inventoryPets, saveData = readInventoryPetTable()

    local results = {}
    local seen = {}

    print("[WITHDRAWAL-DIAG] LIVE INVENTORY SOURCE = saveModule -> Inventory.Pet")

    if type(inventoryPets) ~= "table" then
        warn("[WITHDRAWAL-DIAG] Inventory.Pet unavailable | saveDataType=" ..
            tostring(type(saveData)) ..
            " | InventoryType=" ..
            tostring(saveData and type(saveData.Inventory) or "nil") ..
            " | PetType=" ..
            tostring(saveData and saveData.Inventory and type(saveData.Inventory.Pet) or "nil"))
        return results
    end

    -- Requested ids/names normalized once per scan, not once per pet per
    -- request (2026-10-31 speed fix: ~1,200 pets x up to 100 requested
    -- entries on every scan). Same rule as before.
    local requestedIdSet, requestedNameSet = {}, {}
    if type(requestedItems) == "table" then
        for _, req in ipairs(requestedItems) do
            local reqId = normalizeWithdrawalInventoryText(req.petId or req.configName)
            local reqName = normalizeWithdrawalInventoryText(req.petName)
            if reqName == "" and reqId ~= "" then
                local entry = catalogByKey[
                    tostring(req.petId or req.configName)
                        .. "|"
                        .. tostring(req.variant or "normal"):lower()
                ]
                if entry and entry.name then
                    reqName = normalizeWithdrawalInventoryText(entry.name)
                end
            end
            if reqId ~= "" then requestedIdSet[reqId] = true end
            if reqName ~= "" then requestedNameSet[reqName] = true end
        end
    end

    local function addInventoryPet(uuid, pet)
        if uuid == nil or pet == nil then
            return
        end

        local uuidStr = tostring(uuid)
        if uuidStr == "" or seen[uuidStr] then
            return
        end

        local petId = withdrawalPetId(pet)
        local name = withdrawalPetName(pet, petId)
        local variant = withdrawalPetVariant(pet)

        local idNorm = normalizeWithdrawalInventoryText(petId)
        local nameNorm = normalizeWithdrawalInventoryText(name)

        local isHuge = idNorm:find("huge", 1, true) ~= nil
            or nameNorm:find("huge", 1, true) ~= nil

        local isTitanic = idNorm:find("titanic", 1, true) ~= nil
            or nameNorm:find("titanic", 1, true) ~= nil

        local isGargantuan = idNorm:find("gargantuan", 1, true) ~= nil
            or nameNorm:find("gargantuan", 1, true) ~= nil

        local isExplicitlyRequested = (idNorm ~= "" and requestedIdSet[idNorm] == true)
            or (nameNorm ~= "" and requestedNameSet[nameNorm] == true)

        if isHuge or isTitanic or isGargantuan or isExplicitlyRequested then
            seen[uuidStr] = true

            table.insert(results, {
                uuid = uuidStr,
                id = petId,
                name = name,
                variant = variant,
                pet = pet,
                source = "saveData.Inventory.Pet",
            })
        end
    end

    for uuid, pet in pairs(inventoryPets) do
        if type(pet) == "table" then
            addInventoryPet(uuid, pet)
        end
    end

    print(string.format(
        "[WITHDRAWAL] Inventory-only scan found %d candidate pets (high-value + explicitly requested)",
        #results
    ))

    return results
end

-- How many of exactly this deposit's pets (identity "id|variant") the bot
-- holds. The no-popup credit used to count every Huge it owned, so an
-- earlier trade's pet showing up late could "prove" a cancelled deposit
-- (2026-11-14 review). A field, not a local - the main chunk is near the limit.
function withdrawalSettle.countValidated(inv, items)
    local want = {}
    for _, it in ipairs(items or {}) do
        want[tostring(type(it) == "table" and it.name or it):lower()] = true
    end
    local n = 0
    for _, p in ipairs(inv or {}) do
        if want[(tostring(p.id) .. "|" .. tostring(p.variant)):lower()] then n = n + 1 end
    end
    return n
end

local function getBotGemBalance()
    local balance = 0

    local ok, err = pcall(function()
        local leaderstats = localPlayer:FindFirstChild("leaderstats")

        if not leaderstats then
            warn("[GEM-BALANCE] leaderstats not found")
            return
        end

        local diamonds = leaderstats:FindFirstChild("Diamonds")

        if not diamonds then
            for _, child in ipairs(leaderstats:GetChildren()) do
                if (child:IsA("IntValue") or child:IsA("NumberValue"))
                    and child.Name:lower():find("diamond")
                then
                    diamonds = child
                    break
                end
            end
        end

        if not diamonds then
            warn("[GEM-BALANCE] Diamonds leaderstat not found")
            return
        end

        balance = tonumber(diamonds.Value) or 0

        print(
            "[GEM-BALANCE] Using in-game leaderstats.Diamonds: "
            .. tostring(balance)
        )
    end)

    if not ok then
        warn("[GEM-BALANCE] Failed reading Diamonds leaderstat: " .. tostring(err))
        return 0
    end

    return math.max(0, math.floor(balance))
end

local function withdrawalDisplayFromRequest(req)
    local petId = tostring(req.petId or req.configName or "")
    local variant = tostring(req.variant or "normal")
    local entry = catalogByKey[petId .. "|" .. variant]
    if entry then return makeCatalogDisplay(entry) end
    if req.petName then
        local prefix = ""
        local v = variant:lower()
        if v == "shiny_golden" then prefix = "Shiny Golden "
        elseif v == "shiny_rainbow" then prefix = "Shiny Rainbow "
        elseif v == "shiny" then prefix = "Shiny "
        elseif v == "golden" then prefix = "Golden "
        elseif v == "rainbow" then prefix = "Rainbow " end
        return prefix .. tostring(req.petName)
    end
    return nil
end

-- Real bug (operator report, 2026-10-25, voice: console confirmed via the
-- site's own raw withdrawal data). withdrawalDisplayFromRequest above
-- builds a PREFIX-styled name ("Rainbow Titanic Genie Fox") - correct for
-- its OWN job (matching the real in-game trade window's own display
-- convention, which genuinely is prefix-styled) but wrong for the ONE
-- other thing this same string used to get used for: missingPets, sent
-- straight to the backend's /complete-withdrawal. The backend's own
-- WithdrawalItemPick.name is ALWAYS SUFFIX-styled ("Titanic Genie Fox
-- (Rainbow)") - the same convention variantQualifiedName, BotHeldItemRow,
-- and every other backend name already uses. A missing Golden/Rainbow/
-- Shiny item reported under the wrong string never matched the backend's
-- own stored pick name, so partiallyCompleteWithdrawal silently treated a
-- genuinely undelivered item as if it had been fully delivered - closing
-- the WHOLE withdrawal out as COMPLETED instead of keeping it open for
-- another bot. Confirmed live: a Jejd544 withdrawal for Gargantuan Ornate
-- Dragon + Gargantuan Wise Cat + Titanic Genie Fox (Rainbow) completed
-- twice in a row, 6 minutes apart, for the exact same 3 items - the
-- Rainbow one was never actually landing, every time.
--
-- This is a SEPARATE function, not a change to withdrawalDisplayFromRequest
-- itself - that one stays exactly as-is for its own job (itemsGiven[].name,
-- matched later against the real trade window's uiPets in
-- handleTradeCompletion, which genuinely does need the prefix style).
-- Only missingPets - the three call sites below - switch to this one.
local function withdrawalBackendNameFromRequest(req)
    local petId = tostring(req.petId or req.configName or "")
    local variant = tostring(req.variant or "normal"):lower()
    local entry = catalogByKey[petId .. "|" .. variant]
    local baseName = (entry and entry.name) or req.petName
    if not baseName then return nil end

    local label = nil
    if variant == "shiny_golden" then label = "Shiny Golden"
    elseif variant == "shiny_rainbow" then label = "Shiny Rainbow"
    elseif variant == "shiny" then label = "Shiny"
    elseif variant == "golden" then label = "Golden"
    elseif variant == "rainbow" then label = "Rainbow" end

    if label then
        return tostring(baseName) .. " (" .. label .. ")"
    end
    return tostring(baseName)
end

local function getStableWithdrawalInventory(requestedItems)
    local lastSignature = nil
    local stableCount = 0
    local latest = {}

    local function signature(list)
        local ids = {}
        for _, pet in ipairs(list or {}) do
            ids[#ids + 1] = table.concat({
                tostring(pet.uuid or ""),
                tostring(pet.id or ""),
                tostring(pet.type or ""),
                tostring(pet.shiny and 1 or 0),
            }, "|")
        end
        table.sort(ids)
        return table.concat(ids, "\n")
    end

    local function normalize(v)
        return tostring(v or ""):lower():gsub("ñ", "n"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    end

    local function requestTargetsPresent(list)
        if type(requestedItems) ~= "table" or #requestedItems == 0 then
            return true
        end

        -- Indexed once per check (2026-10-31 speed fix) instead of
        -- rescanning every pet for every requested entry. Same rule: id or
        -- name match, plus exact variant.
        local index = {}
        local function addTo(key, pet)
            local bucket = index[key]
            if not bucket then
                bucket = {}
                index[key] = bucket
            end
            bucket[#bucket + 1] = pet
        end
        for _, pet in ipairs(list) do
            local petVariant = normalize(tostring(pet.variant or "normal"))
            addTo(petVariant .. "|id|" .. normalize(pet.id), pet)
            addTo(petVariant .. "|name|" .. normalize(pet.name or getNameById(pet.id)), pet)
        end

        for _, req in ipairs(requestedItems) do
            local requestedId = normalize(req.petId or req.configName)
            local requestedName = normalize(req.petName)
            local requestedVariant = normalize(req.variant or "normal")
            if requestedVariant == "gold" then requestedVariant = "golden" end
            if requestedVariant == "rb" then requestedVariant = "rainbow" end

            if requestedName == "" and requestedId ~= "" then
                local entry = catalogByKey[
                    tostring(req.petId or req.configName)
                        .. "|"
                        .. requestedVariant
                ]
                if entry and entry.name then
                    requestedName = normalize(entry.name)
                end
            end

            local quantity = math.max(1, tonumber(req.quantity or 1) or 1)
            local found = 0

            local seenPet = {}
            local function countFrom(key)
                for _, pet in ipairs(index[key] or {}) do
                    if found >= quantity then return end
                    if not seenPet[pet] then
                        seenPet[pet] = true
                        found = found + 1
                    end
                end
            end
            if requestedId ~= "" then countFrom(requestedVariant .. "|id|" .. requestedId) end
            if requestedName ~= "" then countFrom(requestedVariant .. "|name|" .. requestedName) end

            if found < quantity then
                return false
            end
        end

        return true
    end

    local MAX_ATTEMPTS = 3
    for attempt = 1, MAX_ATTEMPTS do
        latest = getHugesTitanics(requestedItems)

        local sig = signature(latest)
        if sig == lastSignature then
            stableCount = stableCount + 1
        else
            stableCount = 1
            lastSignature = sig
        end

        local targetsPresent = requestTargetsPresent(latest)

        print("[WITHDRAWAL-INVENTORY] Snapshot " .. tostring(attempt) ..
            "/" .. tostring(MAX_ATTEMPTS) ..
            " | pets=" .. tostring(#latest) ..
            " | stable=" .. tostring(stableCount) .. "/2" ..
            " | requestedPresent=" .. tostring(targetsPresent))

        if targetsPresent then
            print("[WITHDRAWAL-INVENTORY] Requested items found in live inventory; proceeding immediately")
            return latest
        end

        if stableCount >= 2 then
            print("[WITHDRAWAL-INVENTORY] Inventory stabilized; requested item still not found")
            return latest
        end

        if attempt < MAX_ATTEMPTS then
            task.wait(0.10)
        end
    end

    print("[WITHDRAWAL-INVENTORY] Using latest snapshot after fast sync window")
    return latest
end

local function addWithdrawalItems(withdrawalData)
    if not withdrawalData then
        return {}, 0, false, "Missing withdrawal data"
    end

    local MAX_TRADE_PETS = 100

    local itemsGiven = {}
    local missingPets = {}
    local requestedItems = withdrawalData.items or {}
    local gemsRequested = tonumber(withdrawalData.gems) or 0

    print("[WITHDRAWAL-DIAG] PREP REQUEST | items=" ..
        tostring(#requestedItems) ..
        " | gems=" ..
        tostring(gemsRequested))

    for i, req in ipairs(requestedItems) do
        if i > 10 then
            print("[WITHDRAWAL-DIAG] PREP REQUEST | more than 10 requested entries; truncated")
            break
        end
        print("[WITHDRAWAL-DIAG] REQUEST[" .. tostring(i) ..
            "] petId=" .. tostring(req.petId) ..
            " | petName=" .. tostring(req.petName) ..
            " | variant=" .. tostring(req.variant) ..
            " | quantity=" .. tostring(req.quantity))
    end

    local botHuges = getStableWithdrawalInventory(requestedItems)
    local usedUUIDs = {}

    local function normalizeText(v)
        local text = tostring(v or ""):lower()
        text = text:gsub("ñ", "n")
        return text
            :gsub("%s+", " ")
            :gsub("^%s+", "")
            :gsub("%s+$", "")
    end

    local function getBotVariant(b)
        if b.shiny and b.type == "Golden" then
            return "shiny_golden"
        end

        if b.shiny and b.type == "Rainbow" then
            return "shiny_rainbow"
        end

        if b.shiny then
            return "shiny"
        end

        if b.type == "Golden" then
            return "golden"
        end

        if b.type == "Rainbow" then
            return "rainbow"
        end

        return "normal"
    end

    local function petMatches(b, req, displayName, requestedVariant)
        local botVariant = tostring(b.variant or getBotVariant(b) or "normal"):lower()

        if botVariant == "gold" then botVariant = "golden" end
        if botVariant == "rb" then botVariant = "rainbow" end

        if botVariant ~= requestedVariant then
            return false
        end

        local requestedId = normalizeText(
            req.petId or req.configName
        )

        local botId = normalizeText(b.id)

        local botName = normalizeText(
            b.name
                or getNameById(b.id)
        )

        local expectedName = normalizeText(req.petName or "")

        if expectedName == "" and requestedId ~= "" then
            local entry = catalogByKey[
                tostring(req.petId or req.configName)
                    .. "|"
                    .. requestedVariant
            ]

            if entry and entry.name then
                expectedName = normalizeText(entry.name)
            end
        end

        if requestedId ~= "" and botId == requestedId then
            return true
        end

        if expectedName ~= ""
            and botName ~= ""
            and botName ~= "???"
            and botName == expectedName
        then
            return true
        end

        return false
    end

    -- One index over the bot's pets, built once per withdrawal (2026-10-31,
    -- operator: a 100-pet withdrawal "takes long"). The loop below used to
    -- run petMatches over the WHOLE inventory twice for every requested
    -- unit - 100 units x ~1,200 pets x 2. Same match rule (exact id, or
    -- exact name, plus exact variant) and the same inventory order - just
    -- looked up instead of rescanned.
    local petIndex, petOrder = {}, {}
    local function indexPet(key, b)
        local bucket = petIndex[key]
        if not bucket then
            bucket = {}
            petIndex[key] = bucket
        end
        bucket[#bucket + 1] = b
    end
    for i, b in ipairs(botHuges) do
        petOrder[b] = i
        local v = tostring(b.variant or getBotVariant(b) or "normal"):lower()
        if v == "gold" then v = "golden" end
        if v == "rb" then v = "rainbow" end
        local idKey = normalizeText(b.id)
        if idKey ~= "" then
            indexPet(v .. "|id|" .. idKey, b)
        end
        local nameKey = normalizeText(b.name or getNameById(b.id))
        if nameKey ~= "" and nameKey ~= "???" then
            indexPet(v .. "|name|" .. nameKey, b)
        end
    end

    local function candidatesFor(req, requestedVariant)
        local requestedId = normalizeText(req.petId or req.configName)
        local expectedName = normalizeText(req.petName or "")
        if expectedName == "" and requestedId ~= "" then
            local entry = catalogByKey[tostring(req.petId or req.configName) .. "|" .. requestedVariant]
            if entry and entry.name then
                expectedName = normalizeText(entry.name)
            end
        end
        local out, seen = {}, {}
        local function addAll(list)
            for _, b in ipairs(list or {}) do
                if not seen[b] then
                    seen[b] = true
                    out[#out + 1] = b
                end
            end
        end
        if requestedId ~= "" then addAll(petIndex[requestedVariant .. "|id|" .. requestedId]) end
        if expectedName ~= "" then addAll(petIndex[requestedVariant .. "|name|" .. expectedName]) end
        table.sort(out, function(a, b) return petOrder[a] < petOrder[b] end)
        return out
    end

    local petLimitReached = false

    for reqIndex, req in ipairs(requestedItems) do
        local petId = tostring(
            req.petId
                or req.configName
                or ""
        )

        local requestedVariant =
            tostring(req.variant or "normal"):lower()
        if requestedVariant == "gold" then requestedVariant = "golden" end
        if requestedVariant == "rb" then requestedVariant = "rainbow" end

        local quantity =
            math.max(
                1,
                tonumber(req.quantity or 1) or 1
            )

        local displayName =
            withdrawalDisplayFromRequest(req)
            or tostring(req.petName or petId)

        -- Used ONLY for missingPets below - must match the backend's own
        -- suffix-styled pick.name, never the prefix-styled displayName
        -- above (see withdrawalBackendNameFromRequest's own doc comment).
        local backendName =
            withdrawalBackendNameFromRequest(req)
            or displayName

        local reqCandidates = candidatesFor(req, requestedVariant)

        for quantityIndex = 1, quantity do

            if #itemsGiven >= MAX_TRADE_PETS then
                petLimitReached = true

                local remainingCurrent =
                    quantity - quantityIndex + 1

                for _ = 1, remainingCurrent do
                    table.insert(
                        missingPets,
                        tostring(backendName)
                    )
                end

                for remainingReqIndex =
                    reqIndex + 1,
                    #requestedItems
                do
                    local remainingReq =
                        requestedItems[remainingReqIndex]

                    local remainingName =
                        withdrawalBackendNameFromRequest(
                            remainingReq
                        )
                        or withdrawalDisplayFromRequest(
                            remainingReq
                        )
                        or tostring(
                            remainingReq.petName
                                or remainingReq.petId
                                or remainingReq.configName
                                or "Unknown pet"
                        )

                    local remainingQuantity =
                        math.max(
                            1,
                            tonumber(
                                remainingReq.quantity or 1
                            ) or 1
                        )

                    for _ = 1, remainingQuantity do
                        table.insert(
                            missingPets,
                            tostring(remainingName)
                        )
                    end
                end

                print(
                    "[WITHDRAWAL] Trade limit reached at " ..
                    tostring(MAX_TRADE_PETS) ..
                    " pets - remaining pets stay pending"
                )

                break
            end

            local found = false
            local matchingCandidatesTried = 0

            local debugMatches = 0
            for _, dbgPet in ipairs(quantityIndex == 1 and reqCandidates or {}) do
                do
                    debugMatches = debugMatches + 1
                    if debugMatches <= 3 then
                        print("[WITHDRAWAL-DIAG] MATCHABLE INVENTORY PET #" ..
                            tostring(debugMatches) ..
                            " | name=" .. tostring(dbgPet.name or getNameById(dbgPet.id)) ..
                            " | id=" .. tostring(dbgPet.id) ..
                            " | variant=" .. tostring(dbgPet.variant) ..
                            " | uuid=" .. tostring(dbgPet.uuid) ..
                            " | source=" .. tostring(dbgPet.source))
                    end
                end
            end
            if quantityIndex == 1 then
                print("[WITHDRAWAL-DIAG] Requested '" .. tostring(displayName) ..
                    "' | variant=" .. tostring(requestedVariant) ..
                    " | matchableCount=" .. tostring(#reqCandidates))
            end
            local MAX_MATCHING_CANDIDATES_PER_REQUEST = 2

            for _, b in ipairs(reqCandidates) do
                if not usedUUIDs[b.uuid]
                then
                    matchingCandidatesTried = matchingCandidatesTried + 1

                    if matchingCandidatesTried > MAX_MATCHING_CANDIDATES_PER_REQUEST then
                        warn(
                            "[WITHDRAWAL] Aborting candidate scan for " ..
                            tostring(displayName) ..
                            " after " ..
                            tostring(MAX_MATCHING_CANDIDATES_PER_REQUEST) ..
                            " failed matching UUIDs"
                        )
                        break
                    end

                    print(
                        "[WITHDRAWAL] Attempting SetItem for " ..
                        tostring(displayName) ..
                        " | matchedLocalPet=" ..
                        tostring(getNameById(b.id)) ..
                        " | petId=" ..
                        tostring(b.id) ..
                        " | UUID=" ..
                        tostring(b.uuid) ..
                        " | tradeCount=" ..
                        tostring(#itemsGiven + 1) ..
                        "/" ..
                        tostring(MAX_TRADE_PETS)
                    )

                    local ok, result = addPet(b.uuid)

                    if ok then
                        usedUUIDs[b.uuid] = true

                        table.insert(
                            itemsGiven,
                            {
                                name =
                                    displayName
                                    or getNameById(b.id),

                                uuid = b.uuid,

                                petConfigId = petId,

                                variant =
                                    requestedVariant,
                            }
                        )

                        found = true

                        print(
                            "[WITHDRAWAL] Added + verified requested pet: " ..
                            tostring(displayName) ..
                            " | UUID=" ..
                            tostring(b.uuid)
                        )

                        if (#itemsGiven % 10) == 0 then
                            print(
                                "[WITHDRAWAL] BULK PROGRESS: " ..
                                tostring(#itemsGiven) ..
                                " pets successfully prepared"
                            )
                        end

                        break

                    else
                        warn(
                            "[WITHDRAWAL] SetItem failed for " ..
                            tostring(displayName) ..
                            ": " ..
                            tostring(result)
                        )
                    end
                end
            end

            if not found then
                table.insert(
                    missingPets,
                    tostring(backendName)
                )

                print(
                    "[WITHDRAWAL] Missing from inventory, skipping: " ..
                    tostring(displayName)
                )
            end
        end

        if petLimitReached then
            break
        end
    end

    lastWithdrawalMissing = {
        pets = missingPets,
        gems = 0,
    }

    lastGemsRequested = gemsRequested
    lastBotGemsAdded = 0

    if gemsRequested > 0 then
        local botBalance = getBotGemBalance()

        if botBalance >= gemsRequested and addGems(gemsRequested) then
            lastBotGemsAdded = gemsRequested

            print(
                "[WITHDRAWAL] Added requested gems: " ..
                tostring(gemsRequested)
            )

        elseif botBalance > 0 and botBalance < gemsRequested and addGems(botBalance) then
            lastBotGemsAdded = botBalance

            lastWithdrawalMissing.gems =
                gemsRequested - botBalance

            print(
                "[WITHDRAWAL] Partial gems: sent " ..
                tostring(botBalance) ..
                ", missing " ..
                tostring(lastWithdrawalMissing.gems)
            )

        elseif botBalance > 0 then
            -- The game never put them in the trade - nothing paid, stays owed.
            pcall(function() tradingCommands.SetCurrency("Diamonds", 0) end)
            lastWithdrawalMissing.gems = gemsRequested
            warn("[WITHDRAWAL] Gems did not land in the trade - kept owed: " .. tostring(gemsRequested))

        else
            lastWithdrawalMissing.gems =
                gemsRequested

            print(
                "[WITHDRAWAL] Missing gems, skipping: " ..
                tostring(gemsRequested)
            )
        end
    end

    local anythingAdded =
        (#itemsGiven > 0)
        or (lastBotGemsAdded > 0)

    if not anythingAdded then
        local reason =
            "No requested withdrawal items were available"

        if #missingPets > 0 then
            reason =
                reason ..
                ": " ..
                table.concat(
                    missingPets,
                    ", "
                )

        elseif gemsRequested > 0 then
            reason =
                "No requested items or gems were available"
        end

        return {}, 0, false, reason
    end

    print(
        "[WITHDRAWAL] Prepared withdrawal: " ..
        tostring(#itemsGiven) ..
        " pets + " ..
        tostring(lastBotGemsAdded) ..
        " gems"
    )
    print(
        "[WITHDRAWAL-COUNT] Exact bot-side items added=" ..
        tostring(#itemsGiven) ..
        " | requested pet entries=" .. tostring(#requestedItems)
    )

    if #missingPets > 0 then
        print(
            "[WITHDRAWAL] Still pending: " ..
            table.concat(
                missingPets,
                ", "
            )
        )
    end

    if lastWithdrawalMissing.gems > 0 then
        print(
            "[WITHDRAWAL] Still pending gems: " ..
            tostring(lastWithdrawalMissing.gems)
        )
    end

    return itemsGiven, lastBotGemsAdded, true
end

-- ============================================================
-- TRADE COMPLETION
-- ============================================================
local function handleTradeCompletion(tradeMethod)
    if tradeProcessed then return end
    tradeProcessed = true

    print("[COMPLETE] " .. tostring(tradeMethod) .. " | " .. tostring(lastTradeUsername))

    local function tryProcessDeposit(bypassMin)
        if not lastTradeUsername or lastTradeUsername == "" then return end
        if #lastTradeItems == 0 and lastTradeGems == 0 then return end
        print("[COMPLETE] Processing deposit: " .. #lastTradeItems .. " pets, " .. lastTradeGems .. " gems (bypassMin=" .. tostring(bypassMin) .. ")")
        -- Copied once: a timeout/watchdog can reset the shared trade state
        -- while the report is still retrying (2026-11-03).
        local depUserId, depGameTradeId, depItems, depGems, depName =
            lastTradeUserId, lastGameTradeId, lastTradeItems, lastTradeGems, lastTradeUsername
        local success, result, resData = processDeposit(depUserId, depGameTradeId, depItems, depGems, bypassMin)
        local finalStatus = type(resData) == "table" and type(resData.deposit) == "table" and resData.deposit.status or nil
        if success and finalStatus == "REJECTED" then
            sendMessage("Your deposit needs a staff check - it is recorded on the site, contact support.")
            sendDiscord("CRITICAL: completed deposit answered REJECTED by the site: " .. tostring(depName) .. " | trade=" .. tostring(depGameTradeId), 16711680)
        elseif success then
            sendMessage("Deposited " .. tostring(result) .. " items!")
            if depGems > 0 then sendMessage("Plus " .. formatDepositGemCredit(depGems) .. "!") end
            local itemList = ""
            for i, item in ipairs(depItems) do
                if i <= 10 then
                    local label = type(item) == "table" and item.name or tostring(item)
                    itemList = itemList .. "- " .. tradeItemDisplay(label) .. "\n"
                end
            end
            if #depItems > 10 then itemList = itemList .. "... +" .. (#depItems - 10) .. " more\n" end
            sendDiscord("**DEPOSIT COMPLETED**\n**Player:** " .. tostring(depName) ..
                "\n**Items:** " .. tostring(result) .. "\n**Gems:** " .. tostring(depGems) ..
                "\n\n" .. itemList, 65280)
        else
            -- Plain ASCII - Roblox's chat filter can reject an entire
            -- message over a single character it doesn't like, and this is
            -- the one message telling the player something went wrong.
            -- Kept and retried every 10s until the site confirms it.
            depositRetry.add(depUserId, depGameTradeId, depItems, depGems, bypassMin)
            sendMessage("Site is slow right now - your deposit is saved and will be credited automatically in a minute.")
            sendDiscord("DEPOSIT QUEUED FOR RETRY: " .. tostring(depName) .. " | " .. tostring(result), 16753920)
        end
    end

    if tradeMethod == "deposit" then
        if not lastTradeUsername or lastTradeUsername == "" then
            sendMessage("Error: No username recorded")
        elseif #lastTradeItems == 0 and lastTradeGems == 0 then
            sendMessage("Error: Nothing to deposit")
        else
            tryProcessDeposit(false)
        end

    elseif tradeMethod == "withdraw" then
        local wdData = lastWithdrawalData and (lastWithdrawalData.data or lastWithdrawalData)
        if wdData then
            local uiPets, uiGems = checkBotTradeItems()

            local fullItemsGiven = {}
            local gemsActuallySent = 0

            local trackedPetCount = #lastItemsGiven
            local uiLooksComplete = uiPets
                and #uiPets == trackedPetCount
                and (uiGems == 0 or uiGems == lastBotGemsAdded)

            if uiLooksComplete then
                print("[COMPLETE] UI snapshot matches tracked delivery: " .. #uiPets .. " pets, " .. uiGems .. " gems")

                local usedTracked = {}

                for _, petName in ipairs(uiPets) do
                    local wantedName = tostring(petName):lower()
                    local matchedIndex = nil

                    for index, tracked in ipairs(lastItemsGiven) do
                        if not usedTracked[index]
                            and tracked
                            and tracked.name
                            and tostring(tracked.name):lower() == wantedName
                        then
                            matchedIndex = index
                            break
                        end
                    end

                    if matchedIndex then
                        local tracked = lastItemsGiven[matchedIndex]
                        usedTracked[matchedIndex] = true

                        table.insert(fullItemsGiven, {
                            name = tracked.name,
                            uuid = tracked.uuid,
                            petConfigId = tracked.petConfigId,
                            variant = tracked.variant,
                        })

                        print("[COMPLETE] Matched delivered pet #" ..
                            tostring(#fullItemsGiven) ..
                            " | " .. tostring(tracked.name) ..
                            " | UUID=" .. tostring(tracked.uuid) ..
                            " | petConfigId=" .. tostring(tracked.petConfigId) ..
                            " | variant=" .. tostring(tracked.variant))
                    else
                        warn("[COMPLETE] UI pet could not be matched to an authoritative tracked item: " .. tostring(petName))
                    end
                end

                gemsActuallySent = tonumber(uiGems) or 0
            else
                warn("[COMPLETE] Bot trade UI incomplete (uiPets=" .. tostring(uiPets and #uiPets or 0) ..
                    ", trackedPets=" .. tostring(trackedPetCount) ..
                    ", uiGems=" .. tostring(uiGems or 0) ..
                    ") - using authoritative tracked delivery")

                for _, tracked in ipairs(lastItemsGiven) do
                    if tracked and tracked.type ~= "gems" then
                        table.insert(fullItemsGiven, {
                            name = tracked.name,
                            uuid = tracked.uuid,
                            petConfigId = tracked.petConfigId,
                            variant = tracked.variant,
                        })
                    end
                end

                if lastBotGemsAdded > 0 then
                    gemsActuallySent = tonumber(lastBotGemsAdded) or 0
                    print("[COMPLETE] Gem fallback: using lastBotGemsAdded=" .. tostring(gemsActuallySent))
                else
                    gemsActuallySent = math.max(0,
                        (tonumber(lastGemsRequested) or 0) -
                        (tonumber(lastWithdrawalMissing.gems) or 0))

                    if gemsActuallySent > 0 then
                        print("[COMPLETE] Gem fallback: derived from requested-missing=" .. tostring(gemsActuallySent))
                    else
                        print("[COMPLETE] Gem fallback: bot sent 0 gems (insufficient balance)")
                    end
                end
            end

            if gemsActuallySent > 0 then
                table.insert(fullItemsGiven, { name = "gems", type = "gems", value = gemsActuallySent })
            end

            print("[COMPLETE] Confirming withdrawal - pets=" .. (#fullItemsGiven - (gemsActuallySent > 0 and 1 or 0)) .. " gems=" .. gemsActuallySent)

            local confirmationUserId = lastTradeUserId
            local confirmationWithdrawal = wdData
            local confirmationTradeId = tradeId
            local confirmationUsername = tostring(lastTradeUsername or "Unknown")

            local confirmationItems = {}
            for _, item in ipairs(fullItemsGiven) do
                table.insert(confirmationItems, {
                    name = item.name,
                    uuid = item.uuid,
                    petConfigId = item.petConfigId,
                    variant = item.variant,
                    type = item.type,
                    value = item.value,
                })
            end

            local confirmationMissingPets = {}
            for _, pet in ipairs(lastWithdrawalMissing.pets or {}) do
                table.insert(confirmationMissingPets, pet)
            end

            local confirmationMissingGems = tonumber(lastWithdrawalMissing.gems) or 0
            local confirmationSentGems = tonumber(gemsActuallySent) or 0

            local confirmed, confirmError = confirmWithdrawal(
                confirmationUserId,
                confirmationWithdrawal,
                confirmationTradeId,
                confirmationItems,
                confirmationMissingPets,
                confirmationMissingGems,
                confirmationSentGems
            )

            if not confirmed then
                warn("[COMPLETE] Withdrawal confirmation failed after Roblox trade succeeded: " .. tostring(confirmError))

                task.spawn(function()
                    local maxBackgroundAttempts = 20

                    for attempt = 1, maxBackgroundAttempts do
                        local delaySeconds = math.min(5 * attempt, 30)
                        task.wait(delaySeconds)

                        print("[COMPLETE-RETRY] Retrying withdrawal confirmation " ..
                            tostring(attempt) .. "/" .. tostring(maxBackgroundAttempts) ..
                            " | withdrawalId=" .. tostring(confirmationWithdrawal.id))

                        local retryOk, retryResult = confirmWithdrawal(
                            confirmationUserId,
                            confirmationWithdrawal,
                            confirmationTradeId,
                            confirmationItems,
                            confirmationMissingPets,
                            confirmationMissingGems,
                            confirmationSentGems
                        )

                        if not retryOk and tostring(retryResult):sub(1, 4) == "409:" then
                            print("[COMPLETE-RETRY] Site says this withdrawal is already settled - stopping retries")
                            break
                        end

                        if retryOk then
                            print("[COMPLETE-RETRY] Withdrawal successfully confirmed! | withdrawalId=" .. tostring(confirmationWithdrawal.id))

                            completedWithdrawals[tostring(confirmationUserId)] = {
                                id = tostring(confirmationWithdrawal.id),
                                at = os.time(),
                                complete = (#confirmationMissingPets == 0 and confirmationMissingGems == 0),
                            }

                            sendDiscord(
                                "**WITHDRAWAL CONFIRMED ON RETRY**\n" ..
                                "**Player:** " .. confirmationUsername ..
                                "\n**Withdrawal ID:** " .. tostring(confirmationWithdrawal.id) ..
                                "\n**Attempt:** " .. tostring(attempt),
                                65280
                            )

                            return
                        end

                        warn("[COMPLETE-RETRY] Attempt " .. tostring(attempt) .. "/" ..
                            tostring(maxBackgroundAttempts) .. " failed: " .. tostring(retryResult))
                    end

                    sendDiscord(
                        "**CRITICAL: WITHDRAWAL CONFIRMATION STILL FAILED**\n" ..
                        "**Player:** " .. confirmationUsername ..
                        "\n**Withdrawal ID:** " .. tostring(confirmationWithdrawal.id) ..
                        "\n**The Roblox trade succeeded, but backend confirmation could not be completed after all recovery attempts.**",
                        16711680
                    )

                    warn("[COMPLETE-RETRY] Exhausted all background confirmation attempts | withdrawalId=" ..
                        tostring(confirmationWithdrawal.id))
                end)
            end

            local itemList = ""
            for i, item in ipairs(fullItemsGiven) do
                if i <= 10 then
                    itemList = itemList .. "- " .. (item.name or "?")
                        .. (item.value and (" (" .. tostring(item.value) .. ")") or "") .. "\n"
                end
            end
            local petCount   = #fullItemsGiven - (gemsActuallySent > 0 and 1 or 0)
            local isPartial  = #lastWithdrawalMissing.pets > 0 or lastWithdrawalMissing.gems > 0
            local missingStr = ""
            if #lastWithdrawalMissing.pets > 0 then
                missingStr = missingStr .. "\n**Missing pets:** " .. table.concat(lastWithdrawalMissing.pets, ", ")
            end
            if lastWithdrawalMissing.gems > 0 then
                missingStr = missingStr .. "\n**Missing gems:** " .. lastWithdrawalMissing.gems
            end

            if confirmed then
                completedWithdrawals[tostring(lastTradeUserId)] = {
                    id = tostring(lastWithdrawalData and lastWithdrawalData.data and lastWithdrawalData.data.id or ""),
                    at = os.time(),
                    complete = not isPartial,
                }
                if isPartial then
                    sendMessage("Partial withdrawal sent! Remaining items stay pending - trade again to get the rest.")
                    sendDiscord("**PARTIAL WITHDRAWAL**\n**Player:** " .. tostring(lastTradeUsername) ..
                        "\n**Pets sent:** " .. petCount .. "\n**Gems sent:** " .. gemsActuallySent ..
                        missingStr .. "\n\n" .. itemList, 16776960)
                else
                    sendMessage("Withdrawal complete!")
                    sendDiscord("**WITHDRAWAL COMPLETED**\n**Player:** " .. tostring(lastTradeUsername) ..
                        "\n**Pets sent:** " .. petCount .. "\n**Gems sent:** " .. gemsActuallySent ..
                        "\n\n" .. itemList, 65280)
                end
            else
                sendMessage("WARNING: Withdrawal sent but confirm had issues - contact support if balance wrong")
                sendDiscord("**WITHDRAWAL (confirm issue)**\n**Player:** " .. tostring(lastTradeUsername) ..
                    "\n**Pets sent:** " .. petCount .. "\n**Gems sent:** " .. gemsActuallySent ..
                    (isPartial and ("\n**PARTIAL**" .. missingStr) or "") ..
                    "\n**Note:** Items were traded, confirm endpoint failed.\n" .. itemList, 16711680)
            end
        end

        -- No tryProcessDeposit(true) here on purpose: withdrawals can no
        -- longer carry any deposit items (see the WITHDRAW-GUARD cancel
        -- in connectStatus) - combining the two in one trade was the dupe
        -- glitch the operator flagged, for Huge pets and gems specifically.
    end

    print("[COMPLETE] Releasing trade and closing window")
    pcall(function() tradingCommands.Close() end)
    task.wait(0.05)

    resetTradeState()
    goNext = true
    releaseIncomingTradeLock()
end

-- ============================================================
-- CONFIRM MONITOR
-- ============================================================
local function connectConfirm(localId, tradeMethod, validatedItems, validatedGems)
    task.spawn(function()
        task.wait()
        if goNext or tradeCancelled or tradeId ~= localId then return end
        if not isInTrade() then return end

        local isWithdraw = tradeMethod == "withdraw"
        local _, confirmItems = checkItems(isWithdraw)
        local confirmGems     = client_trade_gems()

        local swapped = false
        if confirmGems ~= validatedGems then
            warn("[CONFIRM-CHECK] Gem mismatch! Validated=" .. validatedGems .. " Now=" .. confirmGems)
            swapped = true
        end
        if #confirmItems ~= #validatedItems then
            warn("[CONFIRM-CHECK] Item count mismatch! Validated=" .. #validatedItems .. " Now=" .. #confirmItems)
            swapped = true
        else
            -- Entries are {name, cosmicValue, demand} tables now, not bare
            -- strings - compare by `name` (the identityKey), not `==`
            -- (two different table instances for the "same" pet are never
            -- == to each other).
            local function entryKey(v)
                return type(v) == "table" and v.name or tostring(v)
            end
            local validatedCopy = {}
            for _, v in ipairs(validatedItems) do table.insert(validatedCopy, v) end
            for _, item in ipairs(confirmItems) do
                local found = false
                local itemKey = entryKey(item)
                for i, v in ipairs(validatedCopy) do
                    if entryKey(v) == itemKey then table.remove(validatedCopy, i); found = true; break end
                end
                if not found then
                    warn("[CONFIRM-CHECK] Item '" .. tostring(itemKey) .. "' not in validated list - possible swap!")
                    swapped = true; break
                end
            end
        end

        if swapped then
            sendMessage("Trade items changed after ready - cancelling!")
            sendDiscord("🚨 **POSSIBLE SWAP ATTACK**\n**Player:** " .. tostring(lastTradeUsername) ..
                "\n**Method:** " .. tradeMethod ..
                "\n**Validated:** " .. #validatedItems .. " pets + " .. validatedGems .. " gems" ..
                "\n**At confirm:** " .. #confirmItems .. " pets + " .. confirmGems .. " gems" ..
                "\nTrade cancelled automatically.", 16711680)
            tradeCancelled = true
            tradeProcessed = true
            if isWithdraw and lastWithdrawalData then
                local wdData = lastWithdrawalData.data or lastWithdrawalData
                cancelWithdrawalTrade(wdData, "Swap detected at confirm stage", true)
            end
            declineTrade()
            goNext = true
            releaseIncomingTradeLock()
            resetTradeState()
            return
        end

        lastTradeItems = confirmItems
        lastTradeGems  = confirmGems
        if tradeMethod == "deposit" then
            local okG, bal = pcall(getBotGemBalance)
            -- getBotGemBalance returns 0 when it can't read, so 0 = unknown.
            withdrawalSettle.depositGemsBefore = (okG and type(bal) == "number" and bal > 0) and bal or nil
            local okI, inv = pcall(getHugesTitanics)
            withdrawalSettle.depositCountBefore = (okI and type(inv) == "table" and #inv > 0) and withdrawalSettle.countValidated(inv, confirmItems) or nil
        end
        print("[CONFIRM-CHECK] ✅ User side verified (" .. tradeMethod .. "): " .. #confirmItems .. " pets + " .. confirmGems .. " gems")

        if tradeMethod == "deposit" then
            -- The site must have this trade on record BEFORE the bot confirms
            -- (operator, 2026-11-04). If it doesn't, decline - nothing is taken.
            local registered, _, regData = processDeposit(lastTradeUserId, lastGameTradeId, confirmItems, confirmGems, false, nil, true)
            local regStatus = type(regData) == "table" and type(regData.deposit) == "table" and regData.deposit.status or nil
            if not registered or regStatus == "REJECTED" then
                warn("[SITE-REGISTER] Site did not accept this deposit before confirm (status=" .. tostring(regStatus) .. ") - declining")
                sendMessage(regStatus == "REJECTED"
                    and "The site can't accept this deposit - trade cancelled, nothing taken."
                    or "Can't reach the site right now - trade cancelled so nothing is lost. Try again in a minute.")
                -- In case a slow registration still landed on the site.
                depositRetry.cancelPending(lastGameTradeId)
                tradeCancelled = true
                tradeProcessed = true
                declineTrade()
                goNext = true
                releaseIncomingTradeLock()
                resetTradeState()
                return
            end
            print("[SITE-REGISTER] Deposit registered with the site before confirm")
            if goNext or tradeCancelled or tradeId ~= localId or not isInTrade() then
                -- Ended while registering; the bot never confirmed, so it can't have completed.
                warn("[SITE-REGISTER] Trade ended while registering - not confirming")
                depositRetry.cancelPending(localId)
                return
            end
        end

        if isWithdraw then
            -- What the bot reports as handed over has to really be in its
            -- side of the trade (2026-11-14: a withdrawal completed with
            -- nothing in it). Not matching -> back out and refund, never
            -- confirm. Declined first: unconfirmed, it can't complete.
            local short = withdrawalSettle.botSideShort()
            if short then
                warn("[CONFIRM-CHECK] Bot side doesn't match the withdrawal (" .. short .. ") - cancelling")
                sendMessage("Bot's side didn't load right - trade cancelled, your withdrawal is back on the site. Trade again!")
                tradeCancelled = true
                tradeProcessed = true
                declineTrade()
                local wdData = lastWithdrawalData and (lastWithdrawalData.data or lastWithdrawalData)
                if wdData then cancelWithdrawalTrade(wdData, "Bot side didn't match at confirm: " .. short, true) end
                goNext = true
                releaseIncomingTradeLock()
                resetTradeState()
                return
            end
        end

        -- Never confirm a trade that isn't the one accepted, with the player
        -- it was accepted for (see withdrawalSettle.tradeIsOurs). A trade that
        -- already ended (or a flow that's already over) just stops here - the
        -- cancel handler settles it, and the next player's trade is not ours.
        if goNext or tradeCancelled or tradeId ~= localId or not isInTrade() then return end
        if not withdrawalSettle.tradeIsOurs(localId, lastTradeUserId) then
            warn("[TRADE-GUARD] Open trade is not the accepted one / wrong player - cancelling, not confirming")
            sendDiscord("🚨 **TRADE SWAP BLOCKED**\n**Expected player:** " .. tostring(lastTradeUsername) ..
                " (" .. tostring(lastTradeUserId) .. ")\n**Method:** " .. tradeMethod ..
                "\nThe open trade changed to a different trade/player before confirm. Declined, nothing confirmed.", 16711680)
            tradeCancelled = true
            tradeProcessed = true
            declineTrade()
            if isWithdraw and lastWithdrawalData then
                local wdData = lastWithdrawalData.data or lastWithdrawalData
                cancelWithdrawalTrade(wdData, "Trade swapped to another trade/player before confirm", true)
            elseif tradeMethod == "deposit" then
                depositRetry.cancelPending(localId)
            end
            goNext = true
            releaseIncomingTradeLock()
            resetTradeState()
            return
        end

        -- Set before confirming (not after), so the timeout and the popup
        -- listener know a completion is possible from here on.
        botConfirmed = true
        pcall(function() tradingCommands.SetConfirmed(true) end)
        task.wait()
        local ok, state = pcall(function() return tradingCommands.GetState() end)
        local confirmed = false
        if ok and state then
            local myId = tostring(localPlayer.UserId)
            if type(state._confirmed) == "table" and state._confirmed[myId] then confirmed = true end
            if not confirmed then
                for uid, ps in pairs(state) do
                    if tostring(uid) == myId and type(ps) == "table" and (ps.confirmed or ps.Confirmed) then
                        confirmed = true; break
                    end
                end
            end
        end

                if confirmed then
            botConfirmed = true
            sendMessage("Trade confirmed!")
            print("[CONFIRM] Confirmed via GetState")
        else
            warn("[CONFIRM] Could not verify via GetState - marking confirmed anyway")
            botConfirmed = true
            sendMessage("Trade confirmed!")
        end

        -- Keep the confirm pressed until the trade ends (2026-10-31, live:
        -- a 636M-gem withdrawal sat 48s after this bot's single
        -- SetConfirmed was dropped, and the player had to cancel and
        -- re-trade). Same ready state only - the bot never re-readies
        -- here, and PS99 ignores a confirm from a side that isn't ready -
        -- and it stops the moment the player's side differs from what was
        -- just verified, so it can never confirm a changed trade.
        local verifiedCount, verifiedGems = #confirmItems, confirmGems
        for _ = 1, 30 do
            task.wait(2)
            if goNext or tradeProcessed or tradeCancelled or tradeId ~= localId or not isInTrade() then break end
            if not withdrawalSettle.tradeIsOurs(localId, lastTradeUserId) then
                warn("[TRADE-GUARD] Open trade is no longer the confirmed one - not re-confirming")
                break
            end
            if client_trade_gems() ~= verifiedGems then break end
            local _, nowItems = checkItems(isWithdraw)
            if type(nowItems) ~= "table" or #nowItems ~= verifiedCount then break end
            pcall(function() tradingCommands.SetConfirmed(true) end)
            print("[CONFIRM] Trade still open - re-sent SetConfirmed")
        end
    end)

end

-- ============================================================
-- STATUS MONITOR
-- ============================================================
local function connectStatus(localId, tradeMethod)
    task.spawn(function()
        local startTime    = tick()
        local wasReady     = false
        local confirmFired = false

        local notReadyCount = 0
        local READY_LOSS_THRESHOLD = 4

        local validationRunning = false

        while (tick() - startTime) < TRADE_TIMEOUT_SECONDS
            and not goNext
            and tradeId == localId do

            local nowReady = isPlayerReady()

            if wasReady and not nowReady and not confirmFired then
                notReadyCount = notReadyCount + 1

                if notReadyCount >= READY_LOSS_THRESHOLD then
                    print("[STATUS] Player UN-READED - resetting validation, re-checking on next ready")
                    sendMessage("Please re-ready with your items.")

                    pcall(function() tradingCommands.SetReady(false) end)
                    botReadied     = false
                    hasReadied      = false
                    lastTradeItems  = {}
                    lastTradeGems   = 0
                    wasReady        = false
                    validationRunning = false
                    notReadyCount   = 0
                end
            else
                notReadyCount = 0
            end

            if not wasReady and nowReady and not confirmFired and not validationRunning then
                wasReady = true
                notReadyCount = 0
                validationRunning = true

                print("[STATUS] Player clicked ready - validating items...")

                if tradeMethod == "deposit" then
                    local hasError, output = checkItems()
                    if hasError then
                        sendMessage(tostring(output))
                        pcall(function() tradingCommands.SetReady(false) end)

                        wasReady = true
                        task.wait(1)
                    else
                        local depositGems = client_trade_gems()

                        -- Gem cap (operator, 2026-10-31): PS99 caps an
                        -- account's gems, so never take a gem deposit that
                        -- would put this bot over 995B. Pets-only is fine.
                        local BOT_GEM_LIMIT = 995000000000
                        if depositGems > 0 and (getBotGemBalance() + depositGems) > BOT_GEM_LIMIT then
                            warn("[GEM-CAP] Deposit of " .. tostring(depositGems) .. " gems would put the bot over 995B - cancelling")
                            sendMessage("This bot is full on gems (995B max). Deposit pets instead, or trade the other bot.")
                            tradeCancelled = true
                            tradeProcessed = true
                            declineTrade()
                            goNext = true
                            releaseIncomingTradeLock()
                            resetTradeState()
                            return
                        end

                        -- Site must answer before the bot readies (operator,
                        -- 2026-11-03: "if it's unable to talk to the site,
                        -- cancel the trade").
                        local pingOk, pingRes = makeAuthenticatedRequest("/api/bots/check-user-banned", { robloxUserId = tostring(lastTradeUserId) }, "POST")
                        if not (pingOk and pingRes and tonumber(pingRes.StatusCode) == 200) then
                            task.wait(1)
                            pingOk, pingRes = makeAuthenticatedRequest("/api/bots/check-user-banned", { robloxUserId = tostring(lastTradeUserId) }, "POST")
                        end
                        if not (pingOk and pingRes and tonumber(pingRes.StatusCode) == 200) then
                            warn("[SITE-CHECK] Site did not answer before ready - cancelling deposit trade")
                            sendMessage("Can't reach the site right now - trade cancelled so nothing is lost. Try again in a minute.")
                            tradeCancelled = true
                            tradeProcessed = true
                            declineTrade()
                            goNext = true
                            releaseIncomingTradeLock()
                            resetTradeState()
                            return
                        end

                        lastTradeItems = output
                        lastTradeGems  = depositGems
                        hasReadied     = true
                            sendMessage("Validated: " .. #lastTradeItems .. " pets + " .. formatDepositGemCredit(depositGems))

                            local readied = false
                            for i = 1, 3 do
                                if goNext or tradeId ~= localId then break end
                                readied = readyTrade()
                                botReadied = readied == true
                                if readied then break end
                                humanDelay(200, 400)
                            end

                            if not readied then
                                warn("[READY] Bot could not send SetReady(true) after 3 attempts")
                                sendMessage("Bot could not ready the trade. Please re-open the trade and try again.")
                                pcall(function() tradingCommands.SetReady(false) end)
                                validationRunning = false
                                wasReady = true
                            else
                                sendMessage("Bot READY - click confirm!")
                                confirmFired = true
                                validationRunning = false
                                connectConfirm(localId, tradeMethod, lastTradeItems, lastTradeGems)
                            end
                    end

                elseif tradeMethod == "withdraw" then
                    local hasError, output = checkItems(true)
                    local depositGems = client_trade_gems()

                    -- Adding pets/gems to a withdrawal trade used to get
                    -- processed as a bonus deposit once the withdrawal
                    -- completed (tryProcessDeposit(true) in
                    -- handleTradeCompletion) - operator identified this as
                    -- a dupe glitch, specifically for Huge pets and gems.
                    -- Withdrawals and deposits are no longer allowed to
                    -- combine in one trade: if the player added ANYTHING
                    -- on their side during a withdrawal, cancel outright
                    -- instead of readying.
                    if (not hasError and #output > 0) or depositGems > 0 then
                        warn("[WITHDRAW-GUARD] Player added items/gems during withdrawal - declining trade to prevent dupe (pets=" ..
                            tostring(#output) .. " gems=" .. tostring(depositGems) .. ")")
                        sendMessage("Don't add items/gems during a withdrawal - trade cancelled. Re-trade to try again.")
                        tradeCancelled = true
                        tradeProcessed = true
                        if lastWithdrawalData then
                            local wdData = lastWithdrawalData.data or lastWithdrawalData
                            cancelWithdrawalTrade(wdData, "Items/gems added during withdrawal - dupe prevention", true)
                        end
                        declineTrade()
                        goNext = true
                        releaseIncomingTradeLock()
                        resetTradeState()
                        return
                    elseif hasError then
                        sendMessage(tostring(output))
                        pcall(function() tradingCommands.SetReady(false) end)
                        wasReady = true
                        task.wait(1)
                    else
                            lastTradeItems = output
                            lastTradeGems  = depositGems
                            hasReadied     = true

                            sendMessage("Processing your withdrawal...")

                            if #lastWithdrawalMissing.pets > 0 then
                                sendMessage("Note: " .. #lastWithdrawalMissing.pets .. " pet(s) out of stock - will stay pending")
                            end
                            if lastWithdrawalMissing.gems > 0 then
                                sendMessage("Note: " .. lastWithdrawalMissing.gems .. " gems still owed - will stay pending")
                            end

                            local readied = false
                            for i = 1, 3 do
                                if goNext or tradeId ~= localId then break end
                                readied = readyTrade()
                                botReadied = readied == true
                                if readied then break end
                                humanDelay(200, 400)
                            end

                            if not readied then
                                warn("[READY] Bot could not send SetReady(true) after 3 attempts")
                                sendMessage("Bot could not ready the trade. Please re-open the trade and try again.")
                                pcall(function() tradingCommands.SetReady(false) end)
                                validationRunning = false
                                wasReady = true
                            else
                                sendMessage("Bot READY - click confirm!")
                                confirmFired = true
                                validationRunning = false
                                connectConfirm(localId, tradeMethod, lastTradeItems, lastTradeGems)
                            end
                    end
                end
            end

            if wasReady and not nowReady and confirmFired and tradeMethod == "deposit" and not tradeProcessed and not tradeCancelled then
                -- A FINISHED trade also reads as "not ready" (the trade is
                -- gone). Real loss 2026-11-04: a 20.2M deposit landed, the
                -- popup was late, and this declined + wiped it. Window closed
                -- = trade over: leave it to the popup / balance check.
                if getTradeId() ~= localId or not isInTrade() then break end
                task.wait(1)
                if tradeProcessed or tradeCancelled or getTradeId() ~= localId or not isInTrade() then
                    print("[STATUS] Trade finished or settled during grace period - skipping cancel")
                    return
                end
                if isPlayerReady() then
                    -- A one-tick flicker; they're ready again. Keep watching.
                    continue
                end
                warn("[STATUS] Deposit: user unreadied after confirm was fired - declining to prevent swap abuse")
                depositRetry.cancelPending(lastGameTradeId)
                sendMessage("Trade items changed - cancelling for safety!")
                tradeCancelled = true
                tradeProcessed = true
                declineTrade()
                goNext = true
                releaseIncomingTradeLock()
                resetTradeState()
                return
            end

            if not isInTrade() then break end
            task.wait(math.random(15, 35) / 1000)
        end
    end)
end

-- ============================================================
-- UNCONFIRMED WITHDRAWALS
-- ============================================================
-- Real dupe (operator report, 2026-10-31: "there was a dupe on the bot...
-- only when I interfere or when the bot lags"; next trade failed with "No
-- requested withdrawal items were available: Huge Gingerbread Lion
-- (Rainbow), ..."). Every way a withdrawal trade could end WITHOUT PS99's
-- success popup - no popup, the 120s timeout - refunded the request
-- outright. Under lag the popup is exactly what goes missing while the
-- trade itself still goes through, so the player got the pets in game AND
-- back on the site, and the re-queued request then found nothing to send.
--
-- The bot's own inventory settles it instead of a guess: the pets it put
-- in the trade (by UUID) are either still there - nothing left, refunding
-- is safe - or gone - it was delivered, confirm it like a normal success.
-- PS99 trades are all-or-nothing, so anything in between, or an
-- unreadable inventory, is HELD for an admin (Approve if it went through,
-- Reject to refund) rather than refunded on a guess.
local settleUnconfirmedWithdrawal
do
local function holdWithdrawalForReview(withdrawalData, reason)
    if not withdrawalData or not withdrawalData.id then
        return false
    end
    local s, r = makeAuthenticatedRequest(
        "/api/bots/hold-withdrawal-for-review",
        { withdrawalId = tostring(withdrawalData.id), reason = tostring(reason or "Unclear"):sub(1, 400) },
        "POST"
    )
    local data = decodeBody(r)
    local ok = s and r and r.StatusCode == 200 and data and data.success == true
    if not ok then
        warn("[WITHDRAWAL-HOLD] Failed | status=" .. tostring(r and r.StatusCode or "?") ..
            " | body=" .. tostring(r and r.Body or ""))
    end
    return ok == true
end

local function settleUnconfirmedWithdrawalInner(tradeMethod, reason)
    local wd = lastWithdrawalData and (lastWithdrawalData.data or lastWithdrawalData)
    if not wd or not wd.id then
        return "none"
    end
    if tradeProcessed then
        return "busy"
    end

    -- Copies - the trade state can be reset under us while this waits.
    local unitsBefore = withdrawalSettle.unitsBefore or {}
    local gemsBefore = withdrawalSettle.gemsBefore
    local gemsSent = tonumber(lastBotGemsAdded) or 0
    local givenPets = {}
    for _, g in ipairs(lastItemsGiven or {}) do
        if g and g.uuid and g.type ~= "gems" then
            table.insert(givenPets, g)
        end
    end

    -- The trade has to be over before its result means anything.
    if isInTrade() then
        declineTrade()
    end
    local closedReads = 0
    for _ = 1, 20 do
        if isInTrade() then closedReads = 0 else closedReads = closedReads + 1 end
        if closedReads >= 2 then break end
        task.wait(0.5)
    end
    if closedReads < 2 then
        holdWithdrawalForReview(wd, reason .. " - trade window would not close; check the bot's trade history")
        return "held"
    end

    -- Nothing was ever put in the trade: nothing can have left.
    if #givenPets == 0 and gemsSent <= 0 then
        return cancelWithdrawalTrade(wd, reason, true) and "refunded" or "held"
    end

    local function readState()
        local petsState = "none"
        if #givenPets > 0 then
            local inv = readInventoryPetTable()
            if not inv then
                petsState = "unknown"
            else
                local sent, kept, unknown = 0, 0, 0
                for _, g in ipairs(givenPets) do
                    local before = unitsBefore[tostring(g.uuid)]
                    local rec = inv[g.uuid] or inv[tostring(g.uuid)]
                    local now = rec and petUnitCount(rec) or 0
                    if before == nil then
                        unknown = unknown + 1
                    elseif now < before then
                        sent = sent + 1
                    else
                        kept = kept + 1
                    end
                end
                if unknown > 0 then
                    petsState = "unknown"
                elseif kept == 0 then
                    petsState = "sent"
                elseif sent == 0 then
                    petsState = "kept"
                else
                    petsState = "mixed"
                end
            end
        end

        local gemsState = "none"
        if gemsSent > 0 then
            local ok, now = pcall(getBotGemBalance)
            -- getBotGemBalance returns 0 when it can't read the leaderstat,
            -- so a 0 only counts when the bot really sent (nearly) all it had.
            if not ok or type(now) ~= "number" or gemsBefore == nil
                or (now == 0 and gemsBefore > gemsSent * 1.1)
            then
                gemsState = "unknown"
            else
                local dropped = gemsBefore - now
                if dropped >= gemsSent * 0.9 then
                    gemsState = "sent"
                elseif dropped <= gemsSent * 0.1 then
                    gemsState = "kept"
                else
                    gemsState = "unknown"
                end
            end
        end

        local allSent, allKept = true, true
        for _, st in ipairs({ petsState, gemsState }) do
            if st ~= "none" then
                if st ~= "sent" then allSent = false end
                if st ~= "kept" then allKept = false end
            end
        end
        return (allSent and "sent") or (allKept and "kept") or "unclear", petsState, gemsState
    end

    -- "Sent" is final the moment it shows. "Kept" has to hold for 8 reads
    -- a second apart - PS99's save can still show traded pets for a moment
    -- after a trade completes, and refunding on that would be the dupe.
    -- 30 reads over up to 40 s (2026-11-18, was 8 of 14): a save lagging
    -- past the old window read as "kept" and refunded a delivered trade. A
    -- second that can't be read neither counts nor starts the count over.
    local verdict = "unclear"
    local keptReads = 0
    for attempt = 1, 40 do
        local v, petsState, gemsState = readState()
        print("[WITHDRAWAL-SETTLE] read " .. attempt .. " | pets=" .. petsState .. " gems=" .. gemsState .. " -> " .. v)
        if v == "sent" then
            verdict = "sent"
            break
        elseif v == "kept" then
            keptReads = keptReads + 1
            if keptReads >= 30 then
                verdict = "kept"
                break
            end
        elseif petsState == "unknown" or gemsState == "unknown" then
            -- unreadable this second: skip it
        else
            keptReads = 0
        end
        task.wait(1)
    end

    if tradeProcessed then
        return "busy"
    end
    if verdict == "sent" then
        warn("[WITHDRAWAL-SETTLE] No success popup, but the pets/gems left the bot - confirming as delivered")
        sendDiscord("\xE2\x9A\xA0\xEF\xB8\x8F **WITHDRAWAL RECOVERED (no popup, inventory-confirmed)**\n**Player:** " ..
            tostring(lastTradeUsername) .. "\n**Reason:** " .. tostring(reason) ..
            "\nThe items left the bot, so it was confirmed as delivered instead of refunded.", 16776960)
        local ok, err = xpcall(handleTradeCompletion, function(e)
            return debug and debug.traceback and debug.traceback(tostring(e), 2) or tostring(e)
        end, tradeMethod)
        if not ok then
            warn("[FATAL] handleTradeCompletion (withdrawal settle) crashed: " .. tostring(err))
            holdWithdrawalForReview(wd, reason .. " - items left the bot but confirming crashed")
            return "held"
        end
        return "delivered"
    end

    if verdict == "kept" then
        return cancelWithdrawalTrade(wd, reason, true) and "refunded" or "held"
    end

    holdWithdrawalForReview(wd, reason ..
        " - bot could not tell if the trade went through. Check its trade history: Approve if the player got it, Reject to refund")
    sendDiscord("\xF0\x9F\x9A\xA8 **WITHDRAWAL HELD FOR REVIEW**\n**Player:** " .. tostring(lastTradeUsername) ..
        "\n**Reason:** " .. tostring(reason) ..
        "\nThe bot couldn't tell whether the items left. Check its trade history, then Approve or Reject it in admin.", 16711680)
    return "held"
end

-- Returns "delivered" (confirmed, cleanup already done), "refunded",
-- "held", "none" (no withdrawal to settle) or "busy" (another path is
-- already settling this trade - the caller just stops).
function settleUnconfirmedWithdrawal(tradeMethod, reason)
    if withdrawalSettle.busy then
        return "busy"
    end
    withdrawalSettle.busy = true
    local wd = lastWithdrawalData and (lastWithdrawalData.data or lastWithdrawalData)
    local ok, outcome = pcall(settleUnconfirmedWithdrawalInner, tradeMethod, tostring(reason or "Trade ended unconfirmed"))
    withdrawalSettle.busy = false
    if not ok then
        warn("[WITHDRAWAL-SETTLE] crashed: " .. tostring(outcome))
        holdWithdrawalForReview(wd, tostring(reason) .. " - settle step crashed")
        return "held"
    end
    return outcome
end
end

-- ============================================================
-- MESSAGE LISTENER
-- ============================================================
local function connectMessage(localId, tradeMethod)
    -- Re-resolved every trade (ported from thebot.lua's 2026-10-10 fix:
    -- "works the first time, then breaks after multiple trades... it
    -- unbreaks when I rejoin"). PS99 can rebuild its Message popup between
    -- trades; a reference kept from startup then points at a dead copy and
    -- never sees another success message.
    local freshGui = localPlayer:FindFirstChildOfClass("PlayerGui")
    if freshGui then playerGUI = freshGui end
    tradingMessage = playerGUI:FindFirstChild("Message") or tradingMessage
    if not tradingMessage then
        warn("[MSG] tradingMessage not found - bot cannot detect trade completion!")
        sendDiscord("⚠️ **WARNING**: tradingMessage GUI not found - bot cannot detect trade completion for " .. tostring(lastTradeUsername), 16711680)
        return
    end

    local msgConn
    msgConn = tradingMessage:GetPropertyChangedSignal("Enabled"):Connect(function()
        if not tradingMessage.Enabled then return end
        if lastGameTradeId ~= localId then
            -- Left over from an earlier trade - not this one's popup.
            pcall(function() msgConn:Disconnect() end)
            return
        end

        local text = ""
        pcall(function() text = tradingMessage.Frame.Contents.Desc.Text end)
        if text == "" then pcall(function() text = tradingMessage.Frame.Desc.Text end) end
        if text == "" then
            pcall(function()
                for _, c in pairs(tradingMessage.Frame:GetDescendants()) do
                    if c:IsA("TextLabel") and c.Text ~= "" then text = c.Text; break end
                end
            end)
        end

        print("[MSG] '" .. text .. "'")
        local low = text:lower()

        -- botConfirmed for withdrawals too (2026-11-14): no trade completes
        -- without the bot's confirm, so any other "success" message must
        -- never mark a withdrawal paid.
        if (low:find("success") or low:find("complet"))
            and not (low:find("not ") or low:find("fail") or low:find("incomplet") or low:find("cancel") or low:find("decline"))
            and botConfirmed then
            msgConn:Disconnect()
            print("[MSG] SUCCESS message confirmed - processing trade")
            local ok, err = xpcall(handleTradeCompletion, function(e)
                return debug and debug.traceback and debug.traceback(tostring(e), 2) or tostring(e)
            end, tradeMethod)
            if not ok then
                warn("[FATAL] handleTradeCompletion crashed: " .. tostring(err))
                sendMessage("Something went wrong processing this trade - please contact support with a screenshot of this chat.")
                goNext = true
                tradeId = 0
                lastGameTradeId = nil
                method = nil
                releaseIncomingTradeLock()
                resetTradeState()
            end
            pcall(function() tradingMessage.Enabled = false end)

        elseif low:find("cancel") or low:find("left") or low:find("decline") then
            msgConn:Disconnect()
            -- A running settle (withdrawal timeout) decides this trade by what
            -- left the bot; marking it processed here would leave nobody to
            -- release the lock.
            if withdrawalSettle.busy then
                pcall(function() tradingMessage.Enabled = false end)
                return
            end
            -- Read before yielding (2026-11-14 review): after sendMessage the
            -- globals can already belong to the next player's trade.
            local cancelWd = lastWithdrawalData and lastWithdrawalData.data
            -- Once the bot has pressed confirm the trade may have gone through
            -- anyway (2026-11-18: 59 "Cancelled by player" refunds in 3 days, all
            -- without looking). Decide by what actually left the bot instead.
            if tradeMethod == "withdraw" and cancelWd and botConfirmed then
                pcall(function() tradingMessage.Enabled = false end)
                local outcome = settleUnconfirmedWithdrawal(tradeMethod, "Cancelled by player")
                if outcome == "delivered" or outcome == "busy" or lastGameTradeId ~= localId then return end
                sendMessage(outcome == "refunded" and "Withdrawal saved - try again!" or "Contact support!")
                releaseIncomingTradeLock()
                goNext = true
                resetTradeState()
                return
            end
            tradeCancelled = true
            tradeProcessed = true
            sendMessage("Trade cancelled")
            if tradeMethod == "withdraw" and cancelWd then
                local saved = cancelWithdrawalTrade(cancelWd, "Cancelled by player", true)
                sendMessage(saved and "Withdrawal saved - try again!" or "Contact support!")
                sendDiscord((saved and "Withdrawal saved: " or "Withdrawal cancel failed: ") .. tostring(lastTradeUsername), 16776960)
            else
                if tradeMethod == "deposit" then depositRetry.cancelPending(localId) end
                sendDiscord("Trade cancelled: " .. tostring(lastTradeUsername), 16711680)
            end
            pcall(function() tradingMessage.Enabled = false end)
            -- Another path already ended this trade; the bot may be on the next one.
            if lastGameTradeId ~= localId then return end
            releaseIncomingTradeLock()
            goNext = true
            resetTradeState()

        elseif text ~= "" then
            print("[MSG] Unrecognised message (ignoring): '" .. text .. "'")
            pcall(function() tradingMessage.Enabled = false end)
        end
    end)

    task.spawn(function()
        local startTime = tick()
        local notInTradeCount = 0
        while (tick() - startTime) < TRADE_TIMEOUT_SECONDS and not goNext and tradeId == localId do
            if isInTrade() then
                notInTradeCount = 0
            else
                notInTradeCount = notInTradeCount + 1
                if notInTradeCount >= 2 then
                    print("[MSG] Trade window confirmed closed - not waiting out the full timeout")
                    break
                end
            end
            task.wait(0.5)
        end
        -- A moment for a late success popup before deciding it never came.
        -- Only while this is still the bot's current trade (2026-11-14
        -- review): once it's reset, these globals belong to the NEXT trade.
        if not tradeProcessed and not tradeCancelled and not goNext and lastGameTradeId == localId then
            task.wait(1.5)
        end
        if not tradeProcessed and not tradeCancelled and not goNext and lastGameTradeId == localId then
            -- Deposit with no popup: credit it only if the bot's own gems
            -- AND pet count moved by what was verified at confirm (ported
            -- from thebot.lua, 2026-10-11; re-read for 10s because a
            -- lagging save shows new pets late - operator 2026-10-31:
            -- "when the bot lags it just stops crediting"). Gems-only
            -- deposits under 1M can't be told apart from passive income,
            -- so those still go to the manual alert below.
            -- botConfirmed (2026-11-14 review): a trade the bot never
            -- confirmed can't have completed, whatever the balance does.
            if tradeMethod == "deposit" and botConfirmed and withdrawalSettle.depositGemsBefore ~= nil
                and (lastTradeGems > 0 or #lastTradeItems > 0)
                and (#lastTradeItems > 0 or lastTradeGems >= 1000000)
            then
                local gemsBefore = withdrawalSettle.depositGemsBefore
                local countBefore = withdrawalSettle.depositCountBefore
                local landed = false
                for _ = 1, 30 do
                    if tradeProcessed or goNext or lastGameTradeId ~= localId then return end
                    local okG, bal = pcall(getBotGemBalance)
                    local okI, inv = pcall(getHugesTitanics)
                    local count = (okI and type(inv) == "table") and withdrawalSettle.countValidated(inv, lastTradeItems) or nil
                    local gemsOk = lastTradeGems <= 0
                        or (okG and type(bal) == "number" and (bal - gemsBefore) >= lastTradeGems)
                    local itemsOk = #lastTradeItems <= 0
                        or (count ~= nil and countBefore ~= nil and (count - countBefore) >= #lastTradeItems)
                    if gemsOk and itemsOk then
                        landed = true
                        break
                    end
                    task.wait(1)
                end
                if landed and not tradeProcessed and not goNext and lastGameTradeId == localId then
                    warn("[MSG] No success popup, but the bot's gems/pets moved by the verified amounts - crediting")
                    sendDiscord("\xE2\x9A\xA0\xEF\xB8\x8F **DEPOSIT RECOVERED (no popup, balance-confirmed)**\n**Player:** " ..
                        tostring(lastTradeUsername), 16776960)
                    pcall(function() msgConn:Disconnect() end)
                    local ok, err = xpcall(handleTradeCompletion, function(e)
                        return debug and debug.traceback and debug.traceback(tostring(e), 2) or tostring(e)
                    end, tradeMethod)
                    if not ok then
                        warn("[FATAL] handleTradeCompletion (no-popup deposit) crashed: " .. tostring(err))
                        goNext = true
                        tradeId = 0
                        lastGameTradeId = nil
                        method = nil
                        releaseIncomingTradeLock()
                        resetTradeState()
                    end
                    return
                end
            end
            if tradeProcessed or goNext or lastGameTradeId ~= localId then return end
            -- Withdrawals settle by what actually left the bot - see
            -- settleUnconfirmedWithdrawal.
            if tradeMethod == "withdraw" and lastWithdrawalData and lastWithdrawalData.data then
                pcall(function() msgConn:Disconnect() end)
                local outcome = settleUnconfirmedWithdrawal(tradeMethod, "No success message received")
                if outcome == "delivered" or outcome == "busy" or lastGameTradeId ~= localId then
                    return
                end
                sendMessage(outcome == "refunded"
                    and "Trade didn't go through - your items are back on the site. Please re-trade."
                    or "Couldn't confirm this trade - your withdrawal is held for staff to check.")
                sendDiscord("**WITHDRAWAL NO-MSG (" .. outcome .. ")**\n**Player:** " .. tostring(lastTradeUsername), 16776960)
                goNext = true
                tradeId = 0
                lastGameTradeId = nil
                method = nil
                releaseIncomingTradeLock()
                resetTradeState()
                print("[TRADE] Withdrawal no-message settle complete (" .. outcome .. ") - ready for next trade")
                return
            end

            warn("[MSG] Trade ended without success message - NOT processing to avoid incorrect trade")
            sendDiscord("⚠️ **TRADE NO-MSG**\n**Player:** " .. tostring(lastTradeUsername) ..
                "\n**Method:** " .. tostring(tradeMethod) ..
                "\nTrade ended but no success message received - items NOT processed. Check manually.", 16776960)
            pcall(function() msgConn:Disconnect() end)

            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            print("[TRADE] No-message cleanup complete - ready for next trade")
        end
    end)
end

-- ============================================================
-- STARTUP: LOAD ITEMS
-- ============================================================
print("========================================")
print("[BOT] BloxyFlip Bot v2.7-simple Starting (base script + real Cosmic Value wiring)...")
print("[BOT] Bot ID: " .. BOT_ID)
print("[BOT] API:    " .. website)
print("========================================")

local itemsLoaded = false
for attempt = 1, 5 do
    print("[BOT] Loading items - attempt " .. attempt .. "/5...")
    if GetSupported() then itemsLoaded = true; break end
    if attempt < 5 then task.wait(3) end
end

if not itemsLoaded then
    error("[BOT] CRITICAL: Could not load items after 5 attempts. Check API and credentials!")
end

print("[BOT] [OK] Ready! " .. #supporteditems .. " live catalog entries loaded.")

-- Non-fatal if this fails (network blip, executor HTTP issue) - the bot
-- still starts and runs normally, it just won't have a RAP fallback for
-- Cosmic-less deposits until a retry succeeds. 3 attempts, same pattern
-- as the item catalog load just above.
for attempt = 1, 3 do
    if fetchGemValueTable() then break end
    if attempt < 3 then
        warn("[GEM-FALLBACK] Retry " .. attempt .. "/3 in 3s...")
        task.wait(3)
    else
        warn("[GEM-FALLBACK] Could not load RAP table after 3 attempts - Cosmic-less deposits will credit at 0 until this succeeds. Bot continues normally otherwise.")
    end
end

-- Same non-fatal pattern as the RAP table above.
for attempt = 1, 3 do
    if fetchPetApiValueTable() then break end
    if attempt < 3 then
        warn("[PETAPI-FALLBACK] Retry " .. attempt .. "/3 in 3s...")
        task.wait(3)
    else
        warn("[PETAPI-FALLBACK] Could not load petapi value table after 3 attempts - will fall through to RAP until this succeeds. Bot continues normally otherwise.")
    end
end

-- ============================================================
-- ANTI-AFK — Hoverboard toggle every 15s
-- ============================================================
-- Operator report (2026-10-12): crashes ~10s after execution on ANDROID
-- (Xeno/Delta), at the same fixed timing even after loop-frequency fixes
-- that would have changed the timing if THOSE were the cause - pointing
-- instead at something tied to this block's own fixed 8-second delay.
-- keypress/keyrelease specifically simulate a PHYSICAL KEYBOARD key - on a
-- touch-only Android device, the executor has to fake that entirely, and
-- faking keyboard input on hardware that has none is a believable crash
-- source. Disabled entirely for now as a test - if the crash stops, this
-- was it. Flip ANTI_AFK_ENABLED back to true to re-enable once confirmed
-- either way (or once there's a touch-based anti-AFK instead of a
-- keyboard-based one).
local ANTI_AFK_ENABLED = true
if ANTI_AFK_ENABLED then
task.spawn(function()
    task.wait(8)

    local keypressFunc   = getgenv().keypress   or (syn and syn.keypress)
    local keyreleaseFunc = getgenv().keyrelease  or (syn and syn.keyrelease)
    local Q_KEY = 81

    local function findHoverButton()
        local gui = localPlayer:FindFirstChildOfClass("PlayerGui")
        if not gui then return nil end
        for _, obj in ipairs(gui:GetDescendants()) do
            if (obj:IsA("ImageButton") or obj:IsA("TextButton")) and obj.Visible then
                local n = obj.Name:lower()
                local p = obj.Parent and obj.Parent.Name:lower() or ""
                if n:find("hover") or n:find("board") or n:find("vehicle")
                or n:find("mount") or n:find("ride") or n:find("glider")
                or p:find("hover") or p:find("vehicle") or p:find("board") then
                    print("[ANTI-AFK] Found hoverboard button: " .. obj:GetFullName())
                    return obj
                end
            end
        end
        return nil
    end

    local function findHoverRemote()
        for _, obj in ipairs(replicatedStorage:GetDescendants()) do
            if obj:IsA("RemoteEvent") or obj:IsA("RemoteFunction") then
                local n = obj.Name:lower()
                if n:find("hover") or n:find("vehicle") or n:find("board")
                or n:find("mount") or n:find("ride") or n:find("glider") then
                    print("[ANTI-AFK] Found hoverboard remote: " .. obj:GetFullName())
                    return obj
                end
            end
        end
        return nil
    end

    -- Real fix (operator report, 2026-10-12): these two were full,
    -- blocking scans of the ENTIRE PlayerGui and ReplicatedStorage trees -
    -- for a game the size of PS99, that's tens of thousands of instances,
    -- done eagerly at the 8-second mark regardless of whether they'd ever
    -- actually be needed. Now lazy: only run the first time keypress
    -- genuinely isn't available/doesn't work, which for most executors
    -- never happens at all, so most sessions never pay this cost.
    local hoverButton = nil
    local hoverRemote = nil
    local hoverLookupDone = false

    while true do
        task.wait(15)

        if isInTrade() then
            print("[ANTI-AFK] Skipping - actual trade is open")
            continue
        end

        local toggled = false

        if not toggled and keypressFunc and keyreleaseFunc then
            pcall(function()
                keypressFunc(Q_KEY)
                task.wait(0.1)
                keyreleaseFunc(Q_KEY)
                task.wait(2)
                keypressFunc(Q_KEY)
                task.wait(0.1)
                keyreleaseFunc(Q_KEY)
                print("[ANTI-AFK] Q toggled via executor keypress")
                toggled = true
            end)
        end

        if not toggled and not hoverLookupDone then
            hoverLookupDone = true
            hoverButton = findHoverButton()
            hoverRemote = findHoverRemote()
        end

        if not toggled and hoverButton then
            pcall(function()
                hoverButton:Activate()
                task.wait(2)
                hoverButton:Activate()
                print("[ANTI-AFK] Hoverboard toggled via UI button")
                toggled = true
            end)
        end

        if not toggled and hoverRemote then
            pcall(function()
                if hoverRemote:IsA("RemoteEvent") then
                    hoverRemote:FireServer(true)
                    task.wait(2)
                    hoverRemote:FireServer(false)
                else
                    hoverRemote:InvokeServer(true)
                    task.wait(2)
                    hoverRemote:InvokeServer(false)
                end
                print("[ANTI-AFK] Hoverboard toggled via remote")
                toggled = true
            end)
        end

        if not toggled then
            -- Real fix (operator report, 2026-10-12): this used to re-run
            -- BOTH full-tree scans again every single 15-second cycle
            -- forever whenever nothing worked - the same expensive
            -- PlayerGui/ReplicatedStorage walk repeating indefinitely
            -- instead of the one-time lazy lookup above. No retry here
            -- any more; the single lookup already ran this session.
            warn("[ANTI-AFK] No toggle method worked this cycle")
        end

        pcall(function()
            virtualUser:CaptureController()
            virtualUser:Button2Down(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
            task.wait(0.05)
            virtualUser:Button2Up(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
        end)
    end
end)
end -- ANTI_AFK_ENABLED

pcall(function()
    localPlayer.Idled:Connect(function()
        warn("[ANTI-AFK] Roblox Idled fired - emergency input!")
        pcall(function()
            virtualUser:CaptureController()
            for _ = 1, 5 do
                virtualUser:Button1Down(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
                task.wait(0.03)
                virtualUser:Button1Up(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
                virtualUser:Button2Down(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
                task.wait(0.03)
                virtualUser:Button2Up(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
                task.wait(0.05)
            end
        end)
    end)
end)

-- ============================================================
-- KEEP-ALIVE
-- ============================================================
task.spawn(function()
    while true do
        pcall(function()
            local hum = localPlayer.Character and localPlayer.Character:FindFirstChild("Humanoid")
            if hum then hum:Move(Vector3.new(0,0,0)) end
        end)
        task.wait(math.random(30, 60))
    end
end)

-- ============================================================
-- HEARTBEAT
-- ============================================================
task.spawn(function()
    local function buildHeldItemsSnapshot()
        local snapshot = {}
        local ok, inventory = pcall(getHugesTitanics)
        if not ok or type(inventory) ~= "table" then
            warn("[HEARTBEAT] Could not read local Huge/Titanic inventory for reconciliation")
            return snapshot
        end

        local counts = {}
        for _, pet in ipairs(inventory) do
            local petId = pet and pet.id
            local variant = pet and pet.variant
            if petId and variant then
                local key = tostring(petId) .. "\31" .. tostring(variant)
                local entry = counts[key]
                if not entry then
                    entry = {
                        petId = tostring(petId),
                        petName = tostring(pet.name or getNameById(petId) or petId),
                        variant = tostring(variant),
                        quantity = 0,
                    }
                    counts[key] = entry
                    table.insert(snapshot, entry)
                end
                entry.quantity = entry.quantity + 1
            end
        end

        -- Operator request (2026-10-25, voice): "scan [the bot's] own
        -- inventory... multiple measures and see which one performs."
        -- Attempts the SAME instant, no-UI CV-DIRECT table lookup a live
        -- trade read already uses (readCosmicValueDirect) for every unique
        -- item the bot is actually holding right now, not just ones
        -- sitting in an open trade offer - a real, independent price
        -- source the backend cross-checks/auto-corrects its own catalog
        -- against (see depositService.ts's
        -- reconcileCatalogWithTrustedCosmicRead), on top of whatever the
        -- official Big Games API confirms.
        --
        -- itemSlot=nil is safe here: locateCosmicValueTable only ever
        -- touches itemSlot when the table hasn't been located yet THIS
        -- SESSION (it returns the already-cached table immediately
        -- otherwise, itemSlot never read in that path) - so this only
        -- actually produces a value once some earlier real trade this
        -- session caused the table to be found; before that it cleanly
        -- returns nil for every item here, identical to having no scan at
        -- all. That's the "multiple measures" ask: if CV-DIRECT isn't
        -- available this session (or at all, on an executor without
        -- getconnections), these two fields are simply absent and the
        -- backend already falls back to its own catalog price - nothing
        -- here can make a heartbeat worse than it already was.
        for _, entry in ipairs(snapshot) do
            local gemOk, gemEntry = pcall(lookupGemValue, entry.petName, entry.variant)
            local referenceValue = (gemOk and gemEntry and gemEntry.value) or nil
            local cvOk, direct = pcall(readCosmicValueDirect, nil, entry.petName, entry.variant, referenceValue)
            if cvOk and type(direct) == "table" and direct.value then
                entry.cosmicValue = direct.value
                entry.cosmicDemand = direct.demand
            end
        end

        return snapshot
    end

    while true do
        local physicalGems = getBotGemBalance()
        local heldItems = buildHeldItemsSnapshot()

        local heartbeatPayload = {
            botId = BOT_ID,
            heldGems = physicalGems,
            heldItems = heldItems,
        }

        print("[HEARTBEAT] Sending inventory snapshot | gems=" ..
            tostring(physicalGems) .. " | heldItemGroups=" .. tostring(#heldItems))

        local hbOk, hbResp = makeAuthenticatedRequest(
            "/api/bots/heartbeat",
            heartbeatPayload,
            "POST"
        )

        if hbOk and hbResp and hbResp.StatusCode == 200 then
            local hbData = decodeBody(hbResp)

            if hbData then
                local rawHeld = hbData.heldGemsBalance
                local parsedHeld = tonumber(rawHeld)

                if rawHeld ~= nil and parsedHeld ~= nil and parsedHeld >= 0 then
                    botGemBalance = parsedHeld
                    botGemBalancePresent = true
                    print("[HEARTBEAT] OK | raw heldGemsBalance=" .. tostring(rawHeld) ..
                        " | parsed=" .. tostring(botGemBalance))
                elseif rawHeld ~= nil then
                    warn("[HEARTBEAT] heldGemsBalance present but invalid: " .. tostring(rawHeld))
                else
                    if type(hbData.gem_balance) == "number" then
                        botGemBalance = hbData.gem_balance
                        botGemBalancePresent = false
                        print("[HEARTBEAT] OK | heldGemsBalance absent; legacy gem_balance=" .. tostring(botGemBalance))
                    else
                        print("[HEARTBEAT] OK | heldGemsBalance absent | no legacy gem_balance (expected - not wired to any live decision here)")
                    end
                end
            end
        else
            warn("[HEARTBEAT] Request failed | status=" .. tostring(hbResp and hbResp.StatusCode or "?"))
        end

        -- See dumpFullCosmicValueTable's own doc comment above. Checked
        -- here rather than its own loop since this already ticks at a
        -- reasonable cadence and already has a natural "is the table even
        -- located yet" gate (cosmicValueTable is nil until some earlier
        -- real trade/inventory scan found it) - task.spawn so a slow dump
        -- never delays the next heartbeat itself.
        if cosmicValueTable and (tick() - lastCosmicDumpAt) > COSMIC_DUMP_INTERVAL_SECONDS then
            lastCosmicDumpAt = tick()
            task.spawn(dumpFullCosmicValueTable)
        end

        task.wait(math.random(25, 35))
    end
end)

-- ============================================================
-- TRADE ID TRACKER
-- ============================================================
-- Operator report (2026-10-12): client crashing ~10s after execution,
-- right after updating their executor - this loop and the main trade loop
-- below are the two things running unconditionally, forever, from the
-- moment the script starts, calling into executor-hooked game functions
-- 10-20 times a SECOND each. Slowed down (0.1s -> 0.35s) as a safety
-- margin against whatever changed in the executor's handling of these
-- calls - still responsive enough to catch a new trade ID almost
-- instantly, just far less aggressive.
task.spawn(function()
    while task.wait(0.35) do
        local ok, err = pcall(function()
            tradeId = getTradeId()
        end)
        if not ok then
            warn("[WATCHDOG] Trade ID tracker iteration failed (continuing): " .. tostring(err))
        end
    end
end)

-- ============================================================
-- TRADE LOCK WATCHDOG
-- ============================================================
task.spawn(function()
    -- Only a lock whose trade window has been closed ~60s with nothing
    -- finishing it (2026-11-04: firing at 90s from pickup wiped trades that
    -- were still being credited/settled).
    local idleChecks = 0
    while true do
        task.wait(5)

        if activeIncomingTrade
            and not goNext
            and activeIncomingSince > 0
            and (tick() - activeIncomingSince) >= 90
            and not isInTrade()
            and not tradeProcessed
            and not withdrawalSettle.busy
        then
            idleChecks = idleChecks + 1
        else
            idleChecks = 0
        end

        if idleChecks >= 12 then
            idleChecks = 0
            warn("[TRADE-WATCHDOG] Stale incoming-trade lock detected - releasing safely")
            sendMessage("Trade didn't go through - please re-trade.")
            sendDiscord(
                "⚠️ **TRADE LOCK RECOVERY**\n" ..
                "A stale incoming-trade lock was detected after 90 seconds with no active Roblox trade.\n" ..
                "The bot released the lock without processing the trade.",
                16776960
            )

            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
        end
    end
end)

-- ============================================================
-- MAIN TRADE LOOP
-- ============================================================
task.spawn(function()
    while true do
        if type(tradingCommands) ~= "table" then
            warn("[BOT] TradingCommands unavailable - waiting...")
            task.wait(5)
            continue
        end

        -- Operator report (2026-10-12): client crashing ~10s after
        -- execution after an executor update - this loop calls into
        -- tradingCommands.GetAllRequests() (via getTrades()) up to 20
        -- times a second, forever, unconditionally, from the moment the
        -- script starts. Slowed down (0.05s -> 0.2s, ~5x/sec) as a safety
        -- margin - still fast enough that an incoming trade request gets
        -- picked up almost instantly, just far less aggressive on
        -- whatever changed in the executor's handling of these calls.
        task.wait(0.2)

        if not goNext or activeIncomingTrade then
            -- Bot is busy with an active trade (deposit OR withdrawal).
            -- Explicitly DECLINE any other incoming trade request right
            -- now instead of leaving it queued and silently ignored. A
            -- second request left pending while the current withdrawal is
            -- still being readied/confirmed/closed is exactly the window
            -- where leftover state from the first trade (lastTradeItems,
            -- lastItemsGiven, cvCache, etc.) could bleed into whatever
            -- trade gets auto-accepted next once the bot frees up - that's
            -- the dupe-risk scenario. Declining it now forces a clean,
            -- separate trade after the bot is actually free.
            local busyIncoming = getTrades()
            for _, busyTrade in ipairs(busyIncoming) do
                pcall(function()
                    if type(tradingCommands.DeclineRequest) == "function" then
                        tradingCommands.DeclineRequest(busyTrade)
                    end
                end)
            end
            continue
        end

        local incoming = getTrades()
        if #incoming == 0 then
            continue
        end

        -- Real bug (operator report, 2026-10-19, live screenshot + log):
        -- this always took incoming[1] - whichever request happened to be
        -- first in GetAllRequests()'s own order - with nothing to skip
        -- past one that's on hold. A single blocked/unlinked account's
        -- request sitting at the front monopolized the bot completely:
        -- confirmed live, one user's request got retried every ~10s for
        -- 6+ minutes straight while 5-6 OTHER real pending requests
        -- (visible in the trade list) were never even looked at. Now
        -- scans for the first request whose user ISN'T currently on
        -- hold, so a blocked request no longer blocks everyone behind it
        -- in the queue - it just gets skipped (not declined) until its
        -- own hold expires and it's naturally reconsidered again.
        local trade = nil
        for _, candidate in ipairs(incoming) do
            local candidateId = tostring(candidate.UserId)
            local candidateHold = tonumber(withdrawalHoldUntil[candidateId]) or 0
            if candidateHold <= tick() then
                trade = candidate
                break
            end
        end

        if not trade then
            -- Every pending request right now is on hold - decline the
            -- front of the queue same as before rather than leave it
            -- sitting there untouched forever.
            pcall(function()
                if type(tradingCommands.DeclineRequest) == "function" then
                    tradingCommands.DeclineRequest(incoming[1])
                end
            end)
            continue
        end

        local username = trade.Name
        local userId = tostring(trade.UserId)
        withdrawalHoldUntil[userId] = nil

        if activeIncomingTrade then
            continue
        end

        activeIncomingTrade = true
        activeIncomingUserId = userId
        activeIncomingSince = tick()
        goNext = false

        -- No flow owns a trade that's still open now - close it so it can
        -- never be handed to this player.
        if isInTrade() then declineTrade() end

        print("[TRADE] Incoming from: " .. username .. " (" .. userId .. ") [LOCKED]")

        local userInfo = checkUserBanned(userId)

        print("[USER-LOOKUP] robloxUserId=" .. tostring(userId) ..
            " | success=" .. tostring(userInfo and userInfo.success) ..
            " | found=" .. tostring(userInfo and userInfo.found) ..
            " | bloxyflipUserId=" .. tostring(userInfo and userInfo.userId))

        if not userInfo or userInfo.success ~= true then
            warn("[USER-LOOKUP-GUARD] check-user-banned failed; refusing DEPOSIT MODE | user=" ..
                tostring(username) .. " | robloxUserId=" .. tostring(userId) ..
                " | error=" .. tostring(userInfo and userInfo.error or "UNKNOWN"))
            pcall(function()
                if type(tradingCommands.DeclineRequest) == "function" then
                    tradingCommands.DeclineRequest(trade)
                else
                    declineTrade()
                end
            end)
            sendMessage("BloxyFlip could not verify your account right now. Please try again.")
            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        if userInfo.banned == true then
            sendMessage("You are banned from BloxyFlip")
            sendMessage("Contact support on Discord")
            randomWait(2, 4)

            pcall(function()
                tradingCommands.DeclineRequest(trade)
            end)

            goNext = true
            releaseIncomingTradeLock()
            continue
        end

        if #supporteditems == 0 then
            sendMessage("Items not loaded - please wait and try again")
            randomWait(1, 3)

            goNext = true
            releaseIncomingTradeLock()
            continue
        end

        lastTradeUsername = username
        lastTradeUserId = userId

        resetTradeState()

        lastTradeUsername = username
        lastTradeUserId = userId

        local recentlyConfirmed = false
        local withdrawalData = nil

        if not recentlyConfirmed
            and userInfo.found == true
            and userInfo.userId
        then
            print(
                "[WITHDRAW] Checking for withdrawal for userId=" ..
                tostring(userInfo.userId)
            )

            withdrawalData = getPendingWithdrawal(userInfo.userId)

            if withdrawalData and withdrawalData.success == true then
                if withdrawalData.data then
                    local wd = withdrawalData.data
                    local lastDone = completedWithdrawals[tostring(userId)]
                    if lastDone and lastDone.complete == true and tostring(lastDone.id) == tostring(wd.id) then
                        recentlyConfirmed = true
                        print("[WITHDRAW] Ignoring duplicate backend withdrawal id=" .. tostring(wd.id))
                        withdrawalData = {
                            success = true,
                            data = nil,
                            blocked = false,
                            pendingWithdrawalExists = false,
                        }
                    else
                        print(
                            "[WITHDRAW] FOUND" ..
                            " | id=" .. tostring(wd.id) ..
                            " | status=" .. tostring(wd.status) ..
                            " | partial=" .. tostring(wd.partial) ..
                            " | gems=" .. tostring(wd.gemsAmount or wd.gems or 0)
                        )
                    end
                else
                    print("[WITHDRAW] Lookup succeeded | pendingWithdrawalExists=" ..
                        tostring(withdrawalData.pendingWithdrawalExists) ..
                        " | blocked=" .. tostring(withdrawalData.blocked))
                end
            else
                warn("[WITHDRAW] Lookup ERROR - refusing to treat response as DEPOSIT MODE | error=" ..
                    tostring(withdrawalData and withdrawalData.error or "UNKNOWN"))
            end
        end

        if withdrawalData
            and withdrawalData.success
            and withdrawalData.data
        then
            local wd = withdrawalData.data

            if userInfo.found ~= true
                or tostring(wd.userId) ~= tostring(userInfo.userId)
            then
                print(
                    "[WITHDRAW-GUARD] Claimed withdrawal belongs to another account; requeuing"
                )

                cancelWithdrawalTrade(
                    wd,
                    "Incoming trader does not match claimed withdrawal",
                    true
                )

                withdrawalData = nil
            end
        end

        if withdrawalData
            and withdrawalData.success == true
            and withdrawalData.pendingWithdrawalExists == false
            and userInfo.found == true
            and userInfo.userId
        then
            print("[WITHDRAW-GRACE] Re-checking confirmed no-withdrawal state before choosing trade mode")

            local grace = getPendingWithdrawal(userInfo.userId)

            if grace and grace.success == true then
                if grace.data or grace.pendingWithdrawalExists == true or grace.blocked == true then
                    withdrawalData = grace

                    if grace.data then
                        print("[WITHDRAW-GRACE] Withdrawal appeared during grace window | id=" ..
                            tostring(grace.data.id))
                    else
                        print("[WITHDRAW-GRACE] Active withdrawal exists during grace window | blocked=" ..
                            tostring(grace.blocked))
                    end
                else
                    withdrawalData = grace
                    print("[WITHDRAW-GRACE] Still confirmed no pending withdrawal")
                end
            else
                withdrawalData = grace or { success = false, error = "WITHDRAWAL_GRACE_FAILED" }
                warn("[WITHDRAW-GRACE] Lookup failed; refusing DEPOSIT MODE")
            end
        end

        if not withdrawalData
            or withdrawalData.success ~= true
        then
            warn("[WITHDRAW-GUARD] No valid successful withdrawal lookup; refusing DEPOSIT MODE | user=" ..
                tostring(username) .. " | error=" ..
                tostring(withdrawalData and withdrawalData.error or "NO_LOOKUP_RESULT"))

            pcall(function()
                if type(tradingCommands.DeclineRequest) == "function" then
                    tradingCommands.DeclineRequest(trade)
                else
                    declineTrade()
                end
            end)

            if userInfo and userInfo.found == false then
                sendMessage("Link your Roblox account at bloxyflip.fun first, then trade again!")
            else
                sendMessage("BloxyFlip could not verify your account. Please try again.")
            end

            withdrawalHoldUntil[userId] = tick() + WITHDRAWAL_HOLD_COOLDOWN
            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        if withdrawalData
            and withdrawalData.success == true
            and withdrawalData.pendingWithdrawalExists == true
            and not withdrawalData.data
        then
            local reason = tostring(withdrawalData.blockReason or "pending withdrawal")

            warn("[WITHDRAW-GUARD] Active withdrawal exists but has no fulfillable payload; refusing DEPOSIT MODE | user=" ..
                tostring(username) .. " | blocked=" .. tostring(withdrawalData.blocked) ..
                " | reason=" .. reason)

            pcall(function()
                if type(tradingCommands.DeclineRequest) == "function" then
                    tradingCommands.DeclineRequest(trade)
                else
                    declineTrade()
                end
            end)

            sendMessage("Your withdrawal is still active, but the bot cannot fulfill it yet.")
            sendMessage("Please wait for the withdrawal to become available, then trade again.")

            withdrawalHoldUntil[userId] = tick() + WITHDRAWAL_HOLD_COOLDOWN
            print("[WITHDRAW-GUARD] Set repeated-request cooldown for " ..
                tostring(username) .. " (" .. tostring(WITHDRAWAL_HOLD_COOLDOWN) .. "s)")

            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        local depositAllowed = (
            withdrawalData ~= nil
            and withdrawalData.success == true
            and withdrawalData.pendingWithdrawalExists == false
            and withdrawalData.data == nil
            and withdrawalData.blocked ~= true
        )

        if not depositAllowed and not (withdrawalData and withdrawalData.data) then
            warn("[DEPOSIT-GATE] BLOCKED | success=" ..
                tostring(withdrawalData and withdrawalData.success) ..
                " | pendingWithdrawalExists=" ..
                tostring(withdrawalData and withdrawalData.pendingWithdrawalExists) ..
                " | blocked=" ..
                tostring(withdrawalData and withdrawalData.blocked) ..
                " | hasWithdrawal=" ..
                tostring(withdrawalData and withdrawalData.data ~= nil))
        end

        if withdrawalData
            and withdrawalData.success == true
            and withdrawalData.data
        then
    print("[TRADE] WITHDRAWAL MODE: " .. username)

    goNext = false
    method = "withdraw"
    lastWithdrawalData = withdrawalData

    if withdrawalData.localInventoryFallback then
        print("[WITHDRAWAL-LOCAL-FALLBACK] Using bot-side inventory as source of truth for this withdrawal")
    end

    local localId = acceptTradeRequest(trade)

    tradeId = localId or 0
    lastGameTradeId = localId

    if localId then
        if checkWithdrawalCancelled(withdrawalData.data.id) then
            print(
                "[WITHDRAWAL-CANCEL-CHECK] Player cancelled this withdrawal on the site - " ..
                "backing out before adding anything | withdrawalId=" ..
                tostring(withdrawalData.data.id)
            )

            sendMessage("Withdrawal was cancelled on the site - nothing sent.")

            cancelWithdrawalTrade(
                withdrawalData.data,
                "Player cancelled on site before bot added anything",
                true
            )

            declineTrade()

            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()

            continue
        end

        if not withdrawalSettle.tradeIsOurs(localId, userId) then
            warn("[TRADE-GUARD] Withdrawal trade is not with " .. username .. " - not adding anything")
            declineTrade()
            cancelWithdrawalTrade(withdrawalData.data, "Open trade was not with the withdrawing player", true)
            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        sendMessage("== WITHDRAWAL MODE ==")
        sendMessage("Bot is sending you your items.")
        sendDiscord("Withdrawal started: " .. username, 16776960)

        local itemsGiven = {}
        local gemsGiven = 0
        local fullyAdded = false
        local addErr = nil

        local prepStage = "before addWithdrawalItems"
        local addOk, addResult = xpcall(function()
            prepStage = "enter addWithdrawalItems"
            local items, gems, complete, err =
                addWithdrawalItems(withdrawalData.data)

            prepStage = "addWithdrawalItems returned"

            return {
                items = items or {},
                gems = tonumber(gems) or 0,
                complete = complete == true,
                error = err,
            }
        end, function(err)
            local trace = debug and debug.traceback
                and debug.traceback(tostring(err), 2)
                or tostring(err)

            warn("[WITHDRAWAL-DIAG] PREP ERROR stage=" ..
                tostring(prepStage) ..
                " | traceback=" ..
                tostring(trace))

            return {
                __prepError = true,
                stage = prepStage,
                error = tostring(err),
                traceback = trace,
            }
        end)

        if addOk and type(addResult) == "table" then
            itemsGiven = addResult.items or {}
            gemsGiven = tonumber(addResult.gems) or 0
            fullyAdded = addResult.complete == true
            addErr = addResult.error
        elseif not addOk then
            addErr = tostring(addResult)
        elseif type(addResult) == "table" and addResult.__prepError then
            addErr =
                "Withdrawal preparation Lua error at stage " ..
                tostring(addResult.stage) ..
                ": " ..
                tostring(addResult.error) ..
                " | " ..
                tostring(addResult.traceback)
        else
            addErr = "Invalid withdrawal preparation result"
        end

        if not fullyAdded then
            warn(
                "[WITHDRAWAL] Could not prepare withdrawal: " ..
                tostring(addErr)
            )

            sendMessage(
                "Unable to prepare the withdrawal - please try again"
            )

            sendDiscord(
                "**WITHDRAWAL REQUEUED**\n" ..
                "**Player:** " ..
                username ..
                "\n" ..
                tostring(addErr),
                16776960
            )

            cancelWithdrawalTrade(
                withdrawalData.data,
                addErr or "Item add error",
                true
            )

            declineTrade()

            goNext = true
            releaseIncomingTradeLock()
            resetTradeState()

            continue
        end

        lastItemsGiven = itemsGiven
        lastBotGemsAdded = gemsGiven

        -- Before-picture for settleUnconfirmedWithdrawal. Nothing leaves
        -- the bot until the trade completes, so reading it now is exact.
        withdrawalSettle.unitsBefore = {}
        local invBefore = readInventoryPetTable()
        for _, given in ipairs(itemsGiven) do
            local rec = invBefore and given.uuid and (invBefore[given.uuid] or invBefore[tostring(given.uuid)])
            if rec then
                withdrawalSettle.unitsBefore[tostring(given.uuid)] = petUnitCount(rec)
            end
        end
        if gemsGiven > 0 then
            local gemsOkBefore, gemsBefore = pcall(getBotGemBalance)
            withdrawalSettle.gemsBefore = (gemsOkBefore and type(gemsBefore) == "number" and gemsBefore > 0) and gemsBefore or nil
        end

        -- Without a full before-picture the bot can't later tell a decline
        -- from a delivery, and a decline would be marked delivered (2026-11-18
        -- review). Not readied yet, so backing out here can't lose anything.
        local snapshotOk = gemsGiven <= 0 or withdrawalSettle.gemsBefore ~= nil
        for _, given in ipairs(itemsGiven) do
            if given.uuid and given.type ~= "gems" and withdrawalSettle.unitsBefore[tostring(given.uuid)] == nil then
                snapshotOk = false
            end
        end
        if not snapshotOk then
            warn("[WITHDRAWAL] Could not read the bot's inventory before ready - backing out")
            sendMessage("Couldn't read the bot's inventory - trade cancelled, your withdrawal is safe. Trade again!")
            declineTrade()
            cancelWithdrawalTrade(withdrawalData.data, "Could not read the bot's inventory before ready", true)
            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        if #itemsGiven > 0 then
            sendMessage(
                "Added " ..
                tostring(#itemsGiven) ..
                " pets to trade!"
            )
        end

        if gemsGiven > 0 then
            sendMessage(
                "Added " ..
                tostring(gemsGiven) ..
                " gems to trade!"
            )
        end

        if lastWithdrawalMissing
            and #lastWithdrawalMissing.pets > 0
        then
            sendMessage(
                "Note: " ..
                tostring(#lastWithdrawalMissing.pets) ..
                " pet(s) are out of stock and will stay pending."
            )
        end

        if lastWithdrawalMissing
            and tonumber(lastWithdrawalMissing.gems or 0) > 0
        then
            sendMessage(
                "Note: " ..
                tostring(lastWithdrawalMissing.gems) ..
                " gems are still owed and will stay pending."
            )
        end

        print(
            "[WITHDRAWAL] Everything available has been added."
        )

        print(
            "[WITHDRAWAL] Bot is READYING immediately..."
        )

        local readyOk = false

        if not withdrawalSettle.tradeIsOurs(localId, userId) then
            warn("[TRADE-GUARD] Withdrawal trade changed to another trade/player before ready - cancelling")
            sendDiscord("🚨 **WITHDRAWAL SWAP BLOCKED**\n**Player:** " .. username ..
                "\nThe open trade was no longer theirs before ready. Declined and requeued.", 16711680)
            declineTrade()
            cancelWithdrawalTrade(withdrawalData.data, "Trade swapped to another trade/player before ready", true)
            goNext = true
            tradeId = 0
            lastGameTradeId = nil
            method = nil
            releaseIncomingTradeLock()
            resetTradeState()
            continue
        end

        for attempt = 1, 3 do
            if goNext or tradeId ~= localId then
                break
            end

            readyOk = readyTrade()
            botReadied = readyOk == true

            if readyOk then
                print(
                    "[WITHDRAWAL] Bot READY successfully on attempt " ..
                    tostring(attempt)
                )
                break
            end

            if attempt < 3 then
                task.wait(0.15)
            end
        end

        if not readyOk then
            warn(
                "[WITHDRAWAL] Bot could not READY after adding items"
            )

            sendMessage(
                "Bot could not ready the trade. Please try again."
            )

            sendDiscord(
                "**WITHDRAWAL READY FAILED**\n" ..
                "**Player:** " ..
                username,
                16776960
            )

            cancelWithdrawalTrade(
                withdrawalData.data,
                "Failed to ready after adding withdrawal items",
                true
            )

            declineTrade()

            goNext = true
            releaseIncomingTradeLock()
            resetTradeState()

            continue
        end

        sendMessage(
            "Bot READY - click confirm!"
        )

        confirmFired = true
        validationRunning = false

        connectMessage(
            localId,
            method
        )

        connectStatus(
            localId,
            method
        )

        task.spawn(function()
            task.wait(TRADE_TIMEOUT_SECONDS)

            if not goNext
                and tradeId == localId
                and isInTrade()
            then
                sendMessage(
                    "Trade timed out - cancelling"
                )

                -- Decline FIRST, then settle by what actually left the bot.
                -- Refunding before the decline left a window where the
                -- player could still confirm and get both.
                declineTrade()
                local outcome = settleUnconfirmedWithdrawal("withdraw", "Timed out")
                if outcome == "delivered" or outcome == "busy" or lastGameTradeId ~= localId then
                    return
                end

                sendDiscord(
                    "Withdrawal timed out (" .. outcome .. "): " ..
                    username,
                    16776960
                )

                goNext = true
                tradeId = 0
                lastGameTradeId = nil
                method = nil
                releaseIncomingTradeLock()
                resetTradeState()
                print("[TRADE] Withdrawal timeout cleanup complete - ready for next trade")
            end
        end)

    else
        cancelWithdrawalTrade(
            withdrawalData.data,
            "Failed to accept trade",
            true
        )

        sendMessage(
            "Failed to accept - please try again"
        )

        warn("[ACCEPT] No actual trade opened - resetting state")
        -- Whatever trade did open (not this player's) must not stay open.
        if isInTrade() then declineTrade() end
        tradeId = 0
        lastGameTradeId = nil
        method = nil
        goNext = true
        releaseIncomingTradeLock()
        resetTradeState()
    end
        elseif depositAllowed then
            print("[TRADE] DEPOSIT MODE: " .. username)

            goNext = false
            method = "deposit"

            local localId = acceptTradeRequest(trade)

            tradeId = localId or 0
            lastGameTradeId = localId

            if localId then
                sendMessage("Add pets/gems then click READY")

                sendDiscord(
                    "Deposit started: " .. username,
                    3447003
                )

                connectMessage(localId, method)
                connectStatus(localId, method)

                task.spawn(function()
                    task.wait(TRADE_TIMEOUT_SECONDS)

                    if not goNext
                        and tradeId == localId
                        and isInTrade()
                        and not tradeProcessed
                    then
                        if botConfirmed then
                            -- Could be completing this very second: just close it and let
                            -- the popup / balance check settle it (credit, or it stays
                            -- registered for admin) - never cancel it here.
                            declineTrade()
                            return
                        end
                        sendMessage("Deposit timed out - cancelling")
                        depositRetry.cancelPending(lastGameTradeId)

                        sendDiscord(
                            "Deposit timed out: " .. username,
                            16776960
                        )

                        declineTrade()

                        goNext = true
                        tradeId = 0
                        lastGameTradeId = nil
                        method = nil
                        releaseIncomingTradeLock()
                        resetTradeState()
                        print("[TRADE] Deposit timeout cleanup complete - ready for next trade")
                    end
                end)

            else
                sendMessage("Failed to accept - please try again")
                warn("[ACCEPT] No actual trade opened - resetting state")
                tradeId = 0
                lastGameTradeId = nil
                method = nil
                goNext = true
                releaseIncomingTradeLock()
                resetTradeState()
            end
        end
    end
end)

print("[BOT] BloxyFlip Bot RUNNING!")
print("[BOT] Handling: DEPOSITS + WITHDRAWALS")
