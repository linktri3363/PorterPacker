_addon.name = 'PorterPacker'
_addon.author = 'Ivaar, Linktri'
_addon.version = '1.7.0'
_addon.commands = {'porterpacker','packer','po'}

-- VERSIONING (2027-01-01): renumbered to semantic versions (MAJOR.MINOR.PATCH). 1.0.0 is the Linktri base
-- once the core worked everywhere (Odyssey Lobby support, keypress store confirmation); the old 0.0.1.x
-- numbers counted edits. Old -> new: 0.0.1.03 = 1.1.0, .04 = 1.1.1, .05 = 1.2.0, .06 = 1.3.0, .07 = 1.4.0,
-- .08 = 1.5.0, .09 = 1.5.1, .10 = 1.6.0, .11 = 1.7.0. The tags below keep their original numbers.

-- LINKTRI MODIFICATION (2026-07-05): Merged continuous ("all") mode from Gimlic's fork (v0.0.1.02).
-- Continuous mode pulls storage slips from Satchel/Sack/Case, shuttles storable items from the
-- Wardrobes through inventory, returns slips to the bag they came from, and stows retrieved gear
-- into Wardrobes by priority. The 0x0D keypress-based store confirmation (which preserves the
-- game's correct item-name/count messages) is KEPT; Gimlic's 0x0C packet-rewrite confirm was NOT
-- ported. Fixes applied to the ported code: original_retrieve local-shadowing bug (his filter in
-- find_porter_items was permanently inert), global 'i' leak in the retrieve loop, and slip_used
-- moved from file-level state into the loop that uses it.
-- LINKTRI MODIFICATION (2026-07-05, v0.0.1.04): re-timed continuous mode. All coroutine.sleep
-- calls are now gated on work actually happening (items moved / slip moved), and put_away_items
-- exits immediately when idle instead of retrying 4 x 1s. Pack ('all') runs previously wasted
-- roughly 6-10s of sleeps per slip; the trade pacing itself is unchanged.
-- LINKTRI MODIFICATION (2026-07-05, v0.0.1.05): added addon-managed keybinds for continuous
-- mode (see KEYBINDS table below). Bound on load, released on unload.
-- LINKTRI MODIFICATION (2026-07-05, v0.0.1.06): added STOW_RETRIEVED setting (default false).
-- Retrieved gear now stays in inventory instead of being stowed into Wardrobes; unpacking
-- stops with a warning if inventory fills. Slip round-trips to Satchel/Sack/Case are unchanged.
-- LINKTRI MODIFICATION (2026-10-11, v0.0.1.07): code-review fixes.
--   * Re-entrancy guard: a second pack/unpack/repack (e.g. a double keybind press) can no
--     longer start while a continuous run is in progress.
--   * Trade watchdog: if the Porter Moogle never opens a menu after a trade, the state machine
--     resets after TRADE_TIMEOUT seconds instead of staying "busy state: 1" until reload.
--     Continuous-mode waits now time out on lack of progress and stop the run cleanly.
--   * Zoning resets all state. New 'reset' command clears a stuck state by hand.
--   * Every continuous-mode exit path now clears original_retrieve (a stale list used to make
--     the next normal 'pack' silently skip items) and reports "Stopped early" instead of
--     "Completed Movements" when the run was cut short.
--   * Data file lookup now tries Name_JOB.lua before JOB.lua, matching the docs.
--   * Continuous mode rescans inventory after every trade instead of trading from a stale
--     snapshot, stops when a pass makes no progress, and lists anything left in storage.
--   * Slip return logic consolidated into one helper (was copy-pasted six times).
--   * retrieve_items no longer issues duplicate move requests for the same item.
--   * Store auto-confirm waits for the chat line to close instead of pressing Enter into it.
--   * 'export' writes each item once. New 'pack everything' stores every storable item from
--     every reachable bag, no data file needed.
--   * last_update made local; unused get_trade_items/dump_packet_bytes removed.
-- LINKTRI MODIFICATION (2026-10-11, v0.0.1.08): after an unpack/repack finishes, calls DressUp's
-- '//du lockstyle' so the new job's lockstyle set (numbered by job ID) is applied and shows
-- through DressUp's blink prevention. See LOCKSTYLE_AFTER_UNPACK.
-- LINKTRI MODIFICATION (2026-10-15, v0.0.1.09): slips reliably go back to Satchel/Sack/Case.
-- Returns wait for the slip to settle after a trade and confirm the move, every continuous run
-- ends with a sweep of all slips in inventory, and slips that started in inventory go to
-- SLIP_HOME_BAG (Satchel). Any slip that can't be put back is named in chat.
-- Also fixed: 'pack all' with a job file lost the file filter after its first trade and could
-- go on to store gear that isn't in the file.
-- LINKTRI MODIFICATION (2026-12-20, v0.0.1.10): 'stow' command toggles STOW_RETRIEVED in game
-- (//po stow, //po stow on, //po stow off). The choice is saved to data/settings.xml and
-- survives reloads; STOW_RETRIEVED below is only the default for a fresh install.
-- LINKTRI MODIFICATION (2027-01-01, v0.0.1.11): crafting gear. Hold Ctrl+Alt+U and press the craft's
-- letter (A Alchemy, B Bonecraft, C Clothcraft, K Cooking, F Fishing, G Goldsmithing, L Leathercraft,
-- S Smithing, W Woodworking) to unpack data/Name_CRAFT_<Craft>.lua. Ctrl+Alt+U on its own unpacks the
-- job file, on release of U. While crafting gear is out, Ctrl+Alt+P packs the crafting list first, and
-- the next Ctrl+Alt+P packs the job file. Also new: 'craft <name>' command; the DressUp lockstyle step now only runs
-- after unpacking a job file.

-- DEBUG MODE: Set to true to enable debug logging, false to disable
local DEBUG_MODE = false

require('pack')
require('sets')
require('logger')
require('coroutine') -- LINKTRI MODIFICATION: coroutine.sleep used by continuous mode (and keypress confirm)
bit = require('bit')
slips = require('slips')
res = require('resources')

-- LINKTRI MODIFICATION: replaced the old (unused) name map with the bag ID list continuous mode
-- scans for slips and storable items. Despite the name, this includes the slip-holding bags
-- (Satchel/Sack/Case) as well as the Wardrobes.
local equippable_bags = {
    0,      -- Inventory
    5,      -- Satchel
    6,      -- Sack
    7,      -- Case
    8,      -- Wardrobe
    10,     -- Wardrobe 2
    11,     -- Wardrobe 3
    12,     -- Wardrobe 4
    13,     -- Wardrobe 5
    14,     -- Wardrobe 6
    15,     -- Wardrobe 7
    16,     -- Wardrobe 8
}

-- LINKTRI MODIFICATION (v0.0.1.07): bags a slip can be returned to after a continuous-mode trade.
local slip_bags = {5, 6, 7} -- Satchel, Sack, Case
local bag_names = {[5] = 'Satchel', [6] = 'Sack', [7] = 'Case'}

-- LINKTRI MODIFICATION (v0.0.1.09): where continuous mode puts slips that were already in
-- inventory when the run started (e.g. left there by an earlier run). Slips that started in
-- Satchel/Sack/Case always go back to the bag they came from. 5 = Satchel, 6 = Sack,
-- 7 = Case; nil leaves slips that started in inventory where they are.
local SLIP_HOME_BAG = 5

-- LINKTRI MODIFICATION: where continuous mode stows retrieved gear, in order of preference.
local bag_priority = {
    15,     -- Wardrobe 7
    14,     -- Wardrobe 6
    13,     -- Wardrobe 5
    12,     -- Wardrobe 4
    11,     -- Wardrobe 3
    10,     -- Wardrobe 2
    8,      -- Wardrobe
    16,     -- Wardrobe 8
}

-- LINKTRI MODIFICATION: set true to stow retrieved gear into Wardrobes (bag_priority order,
-- Gimlic's original behavior). false = retrieved gear stays in inventory, and unpacking stops
-- with a warning when inventory fills.
local STOW_RETRIEVED = false

-- LINKTRI MODIFICATION (v0.0.1.10): the in-game 'stow' toggle is saved here and overrides the
-- default above. Delete data/settings.xml to go back to the default.
local config = require('config')
local settings = config.load({stow_retrieved = STOW_RETRIEVED})
STOW_RETRIEVED = settings.stow_retrieved == true

-- LINKTRI MODIFICATION (v0.0.1.08): after an unpack/repack finishes, run DressUp's
-- '//du lockstyle', which applies /lockstyleset <main job ID> (WAR=1 ... RUN=22) and lets the
-- new look through DressUp's blink prevention. Needs the modified DressUp; set false to disable.
local LOCKSTYLE_AFTER_UNPACK = true

-- LINKTRI MODIFICATION (v0.0.1.07): seconds to wait for the Porter Moogle's menu after a trade
-- before giving up and resetting. Continuous mode also stops if a trade cycle makes no progress
-- for TRADE_STALL_TIMEOUT seconds (longer, so you have time to confirm a prompt by hand).
local TRADE_TIMEOUT = 5
local TRADE_STALL_TIMEOUT = 15

-- LINKTRI MODIFICATION: keybinds for continuous mode, registered on load / released on unload.
-- Windower bind modifier symbols: ^ = Ctrl, ! = Alt, @ = Win, ~ = Shift, # = Apps key.
-- Edit the left-hand keys to taste. Note these run the same code path as typing the command,
-- so 'pack all' / 'unpack all' / 'repack all' use the default job file (Name_JOB.lua or
-- JOB.lua) and will abort with an error if no file exists for the current job.
local KEYBINDS = {
    ['^!p'] = 'po pack all',      -- Ctrl+Alt+P : store job-file items (crafting gear first, if it's out)
    -- Ctrl+Alt+U (unpack all) is handled by the keyboard event below instead of a bind (v0.0.1.11), so that
    -- Ctrl+Alt+U+<craft letter> can unpack crafting gear. It unpacks the job file when you let go of U.
    ['^!r'] = 'po repack all',    -- Ctrl+Alt+R : store non-file items, retrieve file items
}

-- LINKTRI MODIFICATION (v0.0.1.11): Ctrl+Alt+U+<letter> -> crafting list names
-- (data/Name_CRAFT_<name>.lua). Cooking is K because C is Clothcraft.
local CRAFT_KEYS = {
    [0x1E] = 'Alchemy',      -- A
    [0x30] = 'Bonecraft',    -- B
    [0x2E] = 'Clothcraft',   -- C
    [0x25] = 'Cooking',      -- K
    [0x21] = 'Fishing',      -- F
    [0x22] = 'Goldsmithing', -- G
    [0x26] = 'Leathercraft', -- L
    [0x1F] = 'Smithing',     -- S
    [0x11] = 'Woodworking',  -- W
}
local combo = {ctrl = false, alt = false, key = false, used = false}
local active_craft = nil   -- e.g. 'CRAFT_Cooking' after a craft unpack, until it's packed again

local storing_items = false
local retrieve = {}
local original_retrieve = {}    -- LINKTRI MODIFICATION: master copy of the retrieve list for continuous
                                -- mode. Gimlic's fork declared a shadowing local inside continuous_porter(),
                                -- which left this file-level table empty forever and made the filter in
                                -- find_porter_items() a no-op. Fixed: continuous_porter() now assigns this upvalue.
local store = {}
local state = 0
local last_update = nil         -- LINKTRI MODIFICATION (v0.0.1.07): was an undeclared global
local running = false           -- LINKTRI MODIFICATION (v0.0.1.07): a continuous run is in progress
local abort_requested = false   -- LINKTRI MODIFICATION (v0.0.1.07): set by reset_state() to stop a running continuous pass
local trade_token = nil         -- LINKTRI MODIFICATION (v0.0.1.07): identifies the trade the watchdog is guarding
local lockstyle_pending = false -- LINKTRI MODIFICATION (v0.0.1.08): an unpack/repack is running; set lockstyle when it ends
local zones = {
    [26]  = 621,    -- Tavnazian Safehold - (F-8)
    [50]  = 959,    -- Aht Urhgan Whitegate - (I-11)
    [53]  = 330,    -- Nashmau - (H-6)
    [80]  = 661,    -- Southern San d'Oria [S] - (M-5)
    [87]  = 603,    -- Bastok Markets [S] - (H-7)
    [94]  = 525,    -- Windurst Waters [S] - (L-10)
    [231] = 874,    -- Northern San d'Oria - (K-8)
    [235] = 547,    -- Bastok Markets - (I-9)
    [240] = 870,    -- Port Windurst - (L-6)
    [245] = 10106,  -- Lower Jeuno - (I-6)
    [247] = 138,    -- Rabao - (G-8)
    [248] = 1139,   -- Selbina - (I-9)
    [249] = 338,    -- Mhaura - (I-8)
    [250] = 309,    -- Kazham - (H-9)
    [252] = 246,    -- Norg - (G-7)
    [256] = 43,     -- Western Adoulin - (H-11)
    [280] = 802,    -- Mog Garden
    [279] = 13,     -- Odyssey Lobby (alternate zone ID)
    [298] = 13,     -- Odyssey Lobby (Walk of Echoes [P1])
}

-- DEBUG: Track all discovered zone/menu combinations (only when debug mode is on)
local discovered_zones = {}

local function space_available(bag_id)
    local bag = windower.ffxi.get_bag_info(bag_id)
    return bag.enabled and (bag.max - bag.count) or 0
end

-- LINKTRI MODIFICATION (v0.0.1.07): single place that clears the packet state machine and all
-- queued work. If a continuous run is in progress it is told to stop at its next check.
local function reset_state(reason)
    if reason then
        warning(reason)
    end
    state = 0
    last_update = nil
    trade_token = nil
    retrieve = {}
    original_retrieve = {}
    store = {}
    storing_items = false
    lockstyle_pending = false
    if running then
        abort_requested = true
    end
end

-- LINKTRI MODIFICATION (v0.0.1.08): hand off to DressUp once an unpack/repack has finished.
-- The short wait lets the last retrieved items settle into the bags before the game checks
-- the lockstyle set against what you're carrying.
local function finish_lockstyle()
    if lockstyle_pending and LOCKSTYLE_AFTER_UNPACK then
        windower.send_command('wait 1; du lockstyle')
    end
    lockstyle_pending = false
end

-- LINKTRI MODIFICATION: replaced with Gimlic's version, then re-timed (2026-07-05).
-- His retry loop slept 1s x 4 passes whenever nothing matched, treating "nothing to move" the
-- same as "items haven't landed yet". During pack ('all') runs original_retrieve is empty, so
-- every post-trade call burned ~4s doing nothing. Now: empty list or no target space exits
-- immediately, and the not-landed-yet retry is 3 x 0.4s. Stragglers that land later are swept
-- up by the next post-trade call, the low-space stow, or the final stow pass.
local function put_away_items(items, bags)
    if table.length(items) == 0 then
        return 0
    end
    local inventory = {}
    local count = 0
    local target_space = false
    for __, bag_id in pairs(bags) do
        inventory[bag_id] = space_available(bag_id)
        if inventory[bag_id] > 0 then
            target_space = true
        end
    end
    if not target_space then
        return 0
    end
    for attempt = 1, 4 do
        local moved = false
        for index, item in ipairs(windower.ffxi.get_items(0)) do
            if items[item.id] and item.status == 0 then
                for __, bag_id in pairs(bags) do
                    if inventory[bag_id] > 0 and windower.ffxi.get_bag_info(bag_id).enabled and bag_id ~= 0 then
                        moved = true
                        count = count + item.count
                        inventory[bag_id] = inventory[bag_id] - 1
                        windower.ffxi.put_item(bag_id, index, item.count)
                        break
                    end
                end
            end
        end
        if moved or attempt == 4 then
            break
        end
        coroutine.sleep(0.4)
    end
    return count
end

local function find_item(bags, item_id, count)
    for _, bag_name in pairs(bags) do
        for _, item in ipairs(windower.ffxi.get_items(bag_name)) do
            if item.id == item_id and item.count >= count and item.status == 0 then
                return item
            end
        end
    end
    return nil
end

-- LINKTRI MODIFICATION: replaced with Gimlic's version. Signature changed: 'items' is now an
-- ARRAY of item objects (not a set keyed by id), and 'bags' is a list of source bag IDs.
-- Pulls matching items from the listed bags (skipping inventory itself) into inventory.
-- LINKTRI MODIFICATION (v0.0.1.07): rewritten to pull at most one copy of each item id, and
-- nothing that is already in inventory. Gimlic's version rescanned every bag once per list
-- entry, so a duplicated id issued repeat move requests for the same slot and could count
-- inventory as full early.
local function retrieve_items(items, bags)
    local inventory = space_available(0)
    local count = 0
    local wanted = {}
    local remaining = 0
    for n = 1, #items do
        local id = items[n].id
        if not wanted[id] and not find_item({0}, id, 1) then
            wanted[id] = true
            remaining = remaining + 1
        end
    end
    if remaining == 0 then
        return 0
    end
    for __, bag_id in ipairs(bags) do
        if bag_id ~= 0 and windower.ffxi.get_bag_info(bag_id).enabled then
            for index, item in ipairs(windower.ffxi.get_items(bag_id)) do
                if wanted[item.id] and item.status == 0 then
                    if inventory == 0 then
                        return count
                    end
                    wanted[item.id] = nil
                    remaining = remaining - 1
                    count = count + item.count
                    inventory = inventory - 1
                    windower.ffxi.get_item(bag_id, index, item.count)
                    if remaining == 0 then
                        return count
                    end
                end
            end
        end
    end
    return count
end

local function find_npc(name)
    local npc = windower.ffxi.get_mob_by_name(name)
    if npc and math.sqrt(npc.distance) < 6 and npc.valid_target and npc.is_npc and bit.band(npc.spawn_type, 0xDF) == 2 then
        return npc
    end
    error('%s is not in range':format(name))
end

-- Helper function for debug logging
local function debug_log(message, ...)
    if DEBUG_MODE then
        notice(message:format(...))
    end
end

local function trade_npc(npc, items)
    debug_log('DEBUG: Trading %d items to %s (ID: %d, Index: %d)', #items, npc.name or 'Unknown', npc.id, npc.index)

    -- Enhanced debugging for Odyssey
    if DEBUG_MODE then
        local current_zone = windower.ffxi.get_info().zone
        if current_zone == 298 then
            notice('*** ODYSSEY TRADE ATTEMPT ***')
            notice('NPC Name: %s':format(npc.name or 'nil'))
            notice('NPC ID: %d':format(npc.id))
            notice('NPC Index: %d':format(npc.index))
            notice('NPC Spawn Type: %d':format(npc.spawn_type))
            notice('Items being traded:')
            for i = 1, #items do
                if items[i] and res.items[items[i].id] then
                    notice('  Slot %d: %s (ID: %d, Count: %d)':format(items[i].slot, res.items[items[i].id].name, items[i].id, items[i].count))
                end
            end
        end
    end

    local str = 'I2':pack(0, npc.id)
    for x = 1, 8 do
        str = str .. 'I':pack(items[x] and items[x].count or 0)
    end
    str = str .. 'I2':pack(0, 0)
    for x = 1, 8 do
        str = str .. 'C':pack(items[x] and items[x].slot or 0)
    end
    str = str .. 'C2HI':pack(0, 0, npc.index, #items > 8 and 8 or #items)
    windower.packets.inject_outgoing(0x36, str)
    state = 1
    debug_log('DEBUG: State changed to 1 (waiting for menu)')

    -- LINKTRI MODIFICATION (v0.0.1.07): watchdog. If no Porter menu arrives (trade refused,
    -- pulled out of range, lag spike) the state machine used to sit at 1 forever.
    local token = {}
    trade_token = token
    coroutine.schedule(function()
        if state == 1 and trade_token == token then
            reset_state('The Porter Moogle did not respond to the trade - PorterPacker reset.')
        end
    end, TRADE_TIMEOUT)
end

-- LINKTRI MODIFICATION: now takes a LIST of bag IDs instead of a single bag, so continuous mode
-- can scan Wardrobes/Satchel/Sack/Case. Also skips items queued for retrieval this run
-- (original_retrieve) so continuous mode doesn't re-store gear it just pulled out.
local function find_porter_items(bags)
    local slip_tables = {}
    local item_filter = table.length(store) > 0 and store
    for __, bag in ipairs(bags) do
        for _, item in ipairs(windower.ffxi.get_items(bag)) do
            if item.id ~= 0 and item.status == 0 then
                local slip_id = slips.get_slip_id_by_item_id(item.id)
                if slip_id and not slips.player_has_item(item.id) and
                    (not item_filter or item_filter[item.id]) and not retrieve[item.id] and not original_retrieve[item.id] and
                    (slip_id ~= slips.storages[13] and item.extdata:byte(1) ~= 2 or item.extdata:byte(2)%0x80 >= 0x40 and item.extdata:byte(12) >= 0x80) then

                    slip_tables[slip_id] = slip_tables[slip_id] or {}
                    slip_tables[slip_id][#slip_tables[slip_id]+1] = item
                elseif slips.items[item.id] then
                    slip_tables[item.id] = slip_tables[item.id] or {}
                    table.insert(slip_tables[item.id], 1, item)
                end
            end
        end
    end
    return slip_tables
end

local function porter_trade()
    debug_log('DEBUG: porter_trade() called - State: %d, Storing: %s, Retrieve count: %d', state, tostring(storing_items), table.length(retrieve))

    local npc = find_npc('Porter Moogle')
    if not npc then
        debug_log('DEBUG: Porter Moogle not found - resetting state')
        retrieve = {}
        store = {}
        storing_items = false
        return
    end

    debug_log('DEBUG: Porter Moogle found at distance %.2f', math.sqrt(npc.distance))

    if storing_items then
        debug_log('DEBUG: Processing storing items...')
        for slip_id, items in pairs(find_porter_items({0})) do -- LINKTRI MODIFICATION: table arg per new find_porter_items signature
            if #items > 1 and items[1].id == slip_id then
                debug_log('DEBUG: Found slip %d with %d items to store', slip_id, #items)
                return trade_npc(npc, items)
            end
        end
        store = {}
        storing_items = false
        debug_log('DEBUG: Storing complete')
    end

    if table.length(retrieve) ~= 0 and space_available(0) ~= 0 then
        debug_log('DEBUG: Processing retrieve items...')
        for slip_id, items in pairs(slips.get_player_items()) do
            if items.n ~= 0 then
                for _, item_id in ipairs(items) do
                    if retrieve[item_id] and not find_item(slips.default_storages, item_id, 1) then
                        debug_log('DEBUG: Need to retrieve item %d from slip %d', item_id, slip_id)
                        local slip_item = find_item({slips.default_storages[1]}, slip_id, 1)
                        if slip_item then
                            debug_log('DEBUG: Trading slip %d to retrieve items', slip_id)
                            return trade_npc(npc, {slip_item})
                        else
                            debug_log('DEBUG: Slip %d not found in inventory', slip_id)
                        end
                    end
                end
            end
        end
    end

    retrieve = {}
    debug_log('DEBUG: porter_trade() completed - all operations finished')
    -- LINKTRI MODIFICATION (v0.0.1.08): single (non-"all") unpack is done. During an "all" run
    -- this is reached between trades, so the continuous path handles it instead.
    if not running then
        finish_lockstyle()
    end
end

local function inject_option(npc_id, npc_index, zone_id, menu_id, option_index, bool)
    debug_log('DEBUG: inject_option - NPC: %d, Zone: %d, Menu: %d, Option: %d, Bool: %d', npc_id, zone_id, menu_id, option_index, bool)
    windower.packets.inject_outgoing(0x5B, 'I3H4':pack(0, npc_id, option_index, npc_index, bool, zone_id, menu_id))
    return true
end

local function porter_store(data)
    debug_log('DEBUG: porter_store called')

    -- Check if byte 0x0D is 0 (confirmation needed)
    -- Based on debug output, this is the byte that's 0 when confirmation is needed
    if data:byte(0x0D+1) == 0 then
        debug_log('DEBUG: porter_store - confirmation dialog detected at 0x0D, will auto-confirm with Enter')

        -- Automatically send Enter keypress to confirm the storage
        -- This preserves the game's original messages (showing correct item names and counts)
        coroutine.schedule(function()
            coroutine.sleep(0.2)  -- Increased delay to ensure dialog is fully ready
            -- LINKTRI MODIFICATION (v0.0.1.07): never press Enter into an open chat line (it
            -- would send whatever was half-typed). Wait up to 5s for it to close; otherwise
            -- leave the prompt for the player to confirm by hand.
            local waited = 0
            while state == 2 and windower.ffxi.get_info().chat_open and waited < 50 do
                if waited == 0 then
                    notice('Chat line is open - close it so PorterPacker can confirm, or confirm the Porter prompt yourself.')
                end
                coroutine.sleep(0.1)
                waited = waited + 1
            end
            if state == 2 and not windower.ffxi.get_info().chat_open then  -- Still waiting for confirmation
                debug_log('DEBUG: Sending Enter keypress to auto-confirm storage')
                windower.send_command('setkey enter down')
                coroutine.sleep(0.1)  -- Hold enter slightly longer
                windower.send_command('setkey enter up')
            else
                debug_log('DEBUG: State changed or chat still open before Enter keypress, skipping')
            end
        end, 0)

        -- Return the original unmodified data so the game shows correct messages
        return data
    end

    debug_log('DEBUG: porter_store - no confirmation needed (byte 0x0D is not 0)')
    return false
end

local function porter_retrieve(data, update, zone_id, menu_id)
    debug_log('DEBUG: porter_retrieve called - Zone: %d, Menu: %d', zone_id, menu_id)
    local npc_id = data:unpack('I', 0x04+1)
    local npc_index = data:unpack('H', 0x28+1)
    if space_available(0) ~= 0 then
        local option_index = 0
        local stored_items = update and update:sub(0x04+1, 0x1B+1) or data:sub(0x08+1, 0x1F+1)
        local slip_number = data:unpack('I', 0x24+1) + 1
        debug_log('DEBUG: porter_retrieve - processing slip %d', slip_number)
        for bit_position = 0, 191 do
            if stored_items:unpack('b', math.floor(bit_position/8)+1, bit_position%8+1) == 1 then
                local item_id = slips.items[slips.storages[slip_number]][bit_position+1]
                if item_id and retrieve[item_id] and space_available(0) ~= 0 then -- LINKTRI MODIFICATION: per-item space check from Gimlic's fork; stops selecting once inventory fills mid-menu
                    if update and bit_position == update:unpack('I', 0x2A+1) then
                        debug_log('DEBUG: Item %d retrieved successfully', item_id)
                        retrieve[item_id] = nil
                    else
                        debug_log('DEBUG: Selecting item %d for retrieval', item_id)
                        return inject_option(npc_id, npc_index, zone_id, menu_id, option_index, 1)
                    end
                end
                option_index = option_index + 1
            end
        end
    end
    debug_log('DEBUG: porter_retrieve - finishing, setting state to 3')
    state = 3
    return inject_option(npc_id, npc_index, zone_id, menu_id, 0x40000000, 0)
end

local events = {}
for i,v in pairs(zones) do
    events[i] = {
        [v-1] = porter_store,
        [v] = porter_retrieve
    }
end

local function check_event(data, update)
    local zone_id, menu_id = data:unpack('H2', 0x2A+1)

    -- DEBUG: Log all zone/menu combinations we encounter (only in debug mode)
    if DEBUG_MODE then
        if not discovered_zones[zone_id] then
            discovered_zones[zone_id] = {}
        end
        if not discovered_zones[zone_id][menu_id] then
            discovered_zones[zone_id][menu_id] = true
            local zone_name = res.zones[zone_id] and res.zones[zone_id].name or 'Unknown'
            notice('DEBUG: NEW Zone/Menu discovered - Zone %d (%s), Menu %d':format(zone_id, zone_name, menu_id))

            -- Special handling for zone 298 (Odyssey)
            if zone_id == 298 then
                notice('*** ODYSSEY ZONE 298 DETECTED! Menu ID is %d ***':format(menu_id))
                notice('*** Add this line to zones table: [298] = %d, -- Odyssey Lobby ***':format(menu_id))
            end
        end
    end

    debug_log('DEBUG: check_event - Zone: %d, Menu: %d, Has Handler: %s', zone_id, menu_id, tostring(events[zone_id] and events[zone_id][menu_id] ~= nil))

    if events[zone_id] and events[zone_id][menu_id] then
        if update and update == last_update then
            debug_log('DEBUG: check_event - duplicate update packet ignored')
            return true
        end
        debug_log('DEBUG: check_event - setting state to 2, calling handler')
        state = 2
        last_update = update
        return events[zone_id][menu_id](data, update, zone_id, menu_id)
    else
        debug_log('DEBUG: check_event - NO HANDLER FOUND for Zone %d, Menu %d', zone_id, menu_id)
        if DEBUG_MODE and zone_id == 298 then
            notice('*** This is the missing Odyssey handler! ***')
        end
    end
    return false
end

local function release_event(data, release)
    debug_log('DEBUG: release_event called')
    local zone_id, menu_id = data:unpack('H2', 0x2A+1)
    if menu_id == release:unpack('H', 0x05+1) then
        local npc_id = data:unpack('I', 0x04+1)
        local npc_index = data:unpack('H', 0x28+1)
        debug_log('DEBUG: release_event - releasing menu, resetting state')
        inject_option(npc_id, npc_index, zone_id, menu_id, 0x40000000, 0)
        state = 0
        last_update = nil
        retrieve = {}
        store = {}
        storing_items = false
    end
end

windower.register_event('incoming chunk', function(id, data, modified, injected, blocked)
    local current_zone = windower.ffxi.get_info().zone

    if id == 0x034 then
        -- DEBUG: Always log menu packets for analysis (only in debug mode)
        if DEBUG_MODE then
            local zone_id, menu_id = data:unpack('H2', 0x2A+1)

            if current_zone == 298 or zone_id == 298 then
                notice('DEBUG: Packet 0x034 in Odyssey - Zone: %d, Menu: %d, State: %d':format(zone_id, menu_id, state))
            end
        end

        if state == 1 then
            debug_log('DEBUG: Processing menu packet in state 1')
            return check_event(data)
        end
    elseif id == 0x05C and state == 2 then
        debug_log('DEBUG: Processing update packet 0x05C in state 2')
        check_event(windower.packets.last_incoming(0x34), data)
    elseif id == 0x052 and state ~= 0 then
        debug_log('DEBUG: Processing packet 0x052 in state %d', state)
        if state == 3 then
            debug_log('DEBUG: State 3 - continuing porter operations')
            state = 0
            last_update = nil
            porter_trade()
        elseif state == 2 and data:byte(0x04+1) == 2 then
            debug_log('DEBUG: State 2 - releasing event')
            release_event(windower.packets.last_incoming(0x34), data)
        end
    end
end)

windower.register_event('outgoing chunk', function(id, data, modified, injected, blocked)
    if id == 0x05B and state ~= 0 and not injected then
        debug_log('DEBUG: Manual menu selection detected - setting state to 3')
        state = 3
    end
end)

-- LINKTRI MODIFICATION (v0.0.1.07): zoning mid-trade used to leave the state machine stuck.
windower.register_event('zone change', function()
    if running or state ~= 0 then
        reset_state('Zoned during a Porter Moogle operation - PorterPacker reset.')
    end
end)

-- LINKTRI MODIFICATION (v0.0.1.07): tries the files in the order given; callers now pass
-- Name_JOB before JOB so a character-specific file wins, as documented.
local function load_file(...)
    local file_names = {...}
    for x = 1, 2 do local file_name = file_names[x]
        local file_path = windower.addon_path .. '/data/' .. file_name ..'.lua'
        if windower.file_exists(file_path) then
            local item_table = dofile(file_path)
            local item_names = {}
            for _, name in pairs(item_table) do
                item_names[name:lower()] = true
            end
            local item_ids = {}
            for id, item in pairs(res.items) do
                if item_names[item.name:lower()] or item_names[item.name_log:lower()] then
                    item_ids[id] = true
                end
            end
            if table.length(item_ids) ~= 0 then
                notice('loaded file: %s.lua':format(file_name))
                return item_ids
            end
            error('unable to load items from %s.lua':format(file_name))
            return nil
        end
    end
    error('no matching file found: "%s.lua"':format(table.concat(file_names, '.lua" "', 1, 2)))
    return nil
end

-- LINKTRI MODIFICATION: poll the packet state machine until the current trade cycle finishes
-- (state returns to 0). Note the keypress confirm drives this naturally: the real Enter press
-- emits a genuine (non-injected) 0x05B, the outgoing handler sets state 3, and the following
-- 0x052 resets to 0 and chains porter_trade().
-- LINKTRI MODIFICATION (v0.0.1.07): the old fixed 10s cap returned with the trade still in
-- flight, and the caller then injected the next trade on top of it. Now the timer restarts
-- whenever the state moves (so long chained trades are fine), and a cycle that stalls for
-- TRADE_STALL_TIMEOUT seconds resets the state machine. Returns false if the run must stop.
local function wait_for_trades()
    local idle, total, last = 0, 0, state
    while state ~= 0 and not abort_requested do
        coroutine.sleep(0.1)
        total = total + 1
        if state ~= last then
            last = state
            idle = 0
        else
            idle = idle + 1
        end
        if idle >= TRADE_STALL_TIMEOUT * 10 or total >= 1200 then
            reset_state('Porter Moogle trade stalled - stopping.')
            return false
        end
    end
    return not abort_requested
end

-- LINKTRI MODIFICATION (v0.0.1.07): names of items from original_retrieve that are still
-- stored on slips, for the end-of-run report.
local function still_stored()
    local names = {}
    for slip_id, items in pairs(slips.get_player_items()) do
        if items.n ~= 0 then
            for _, item_id in ipairs(items) do
                if original_retrieve[item_id] and not find_item(slips.default_storages, item_id, 1) then
                    names[#names+1] = res.items[item_id] and res.items[item_id].name or tostring(item_id)
                end
            end
        end
    end
    return names
end

-- LINKTRI MODIFICATION (v0.0.1.07): the background porter_trade() chain clears 'retrieve' when
-- inventory has no matching slips; re-queue anything from the master list that is still stored.
local function requeue_retrieve()
    for slip_id, items in pairs(slips.get_player_items()) do
        if items.n ~= 0 then
            for _, item_id in ipairs(items) do
                if original_retrieve[item_id] and not find_item(slips.default_storages, item_id, 1) then
                    retrieve[item_id] = true
                end
            end
        end
    end
end

-- LINKTRI MODIFICATION: continuous ("all") mode, ported from Gimlic's fork v0.0.1.02.
-- Runs on the addon-command coroutine and blocks until finished (up to 80 passes per phase).
-- Phase 1 (store): pulls each slip's storable items from Wardrobes/Satchel/Sack/Case into
-- inventory, trades them, and returns the slip to whichever bag it came from.
-- Phase 2 (retrieve): pulls needed slips into inventory from wherever they live, trades them,
-- optionally stows retrieved gear into Wardrobes via bag_priority, and returns the slips.
-- LINKTRI MODIFICATION (v0.0.1.07): restructured. Returns true when it ran to completion and
-- false when it stopped early; the caller does all cleanup, so no exit path can leave a stale
-- original_retrieve behind. Each pass rescans the bags instead of reusing a snapshot, each
-- trade is followed by a fresh inventory scan, and a pass that makes no progress ends the phase.
-- LINKTRI MODIFICATION (v0.0.1.09): wait up to 'timeout' seconds for an item to be sitting in
-- inventory (status 0, i.e. not locked by a trade or still in transit). Returns the item or nil.
local function wait_for_inventory_item(item_id, timeout)
    local waited = 0
    while true do
        local item = find_item({0}, item_id, 1)
        if item or waited >= timeout then
            return item
        end
        coroutine.sleep(0.25)
        waited = waited + 0.25
    end
end

-- LINKTRI MODIFICATION (v0.0.1.09): move a slip from inventory to bag_id and confirm it left.
-- Returns true once the slip is out of inventory (or was never there), false if it is still in
-- inventory after two attempts (bag full, disabled, or the move was ignored).
local function move_slip(slip_id, bag_id, settle)
    if not wait_for_inventory_item(slip_id, settle) then
        return true -- not in inventory: nothing to do
    end
    for attempt = 1, 2 do
        if space_available(bag_id) == 0 then
            return false
        end
        local item = find_item({0}, slip_id, 1)
        if not item then
            return true
        end
        windower.ffxi.put_item(bag_id, item.slot, item.count)
        local waited = 0
        while find_item({0}, slip_id, 1) and waited < 2 do
            coroutine.sleep(0.25)
            waited = waited + 0.25
        end
        if not find_item({0}, slip_id, 1) then
            return true
        end
    end
    return false
end

local function continuous_passes(return_slip)
    debug_log('DEBUG: continuous_porter() started - storing: %s, retrieve count: %d', tostring(storing_items), table.length(retrieve))

    -- Trade, wait for the whole chained cycle to finish, optionally stow. false = stop the run.
    local function trade(items)
        local npc = find_npc('Porter Moogle') -- re-check range before each trade
        if not npc then
            return false
        end
        trade_npc(npc, items)
        if not wait_for_trades() then
            return false
        end
        if STOW_RETRIEVED then -- LINKTRI MODIFICATION: optional wardrobe stow
            put_away_items(original_retrieve, bag_priority)
        end
        return true
    end

    -- Save a copy of what needs to be retrieved up front; otherwise items get checked off when
    -- the slip isn't in inventory yet.
    -- LINKTRI MODIFICATION: assigns the file-level upvalue (Gimlic's fork declared a shadowing
    -- local here, which broke the original_retrieve filter in find_porter_items()).
    original_retrieve = {}
    for k, v in pairs(retrieve) do
        original_retrieve[k] = v
    end

    -- Phase 1: store items from all accessible bags
    -- LINKTRI MODIFICATION (v0.0.1.09): keep our own copy of the job-file filter. The
    -- background porter_trade() chain sets store = {} when it runs out of work after a trade,
    -- which made every later pass treat ALL storable items as fair game - 'pack all' could
    -- store gear that isn't in the job file. Restored before every scan.
    local store_filter = store
    local function scan(bags)
        store = store_filter
        return find_porter_items(bags)
    end
    if storing_items then
        local last_storable = nil
        for pass = 1, 80 do
            local all_items = scan(equippable_bags)

            -- count what is storable this pass; on the first pass, flag slips worth getting
            local storable = 0
            for slip_id, items in pairs(all_items) do
                if #items > 1 and items[1].id == slip_id then
                    storable = storable + #items - 1
                elseif pass == 1 and #items > 2 and items[1].id ~= slip_id then
                    local slip_number = slips.get_slip_number_by_id(slip_id)
                    if find_item(slips.default_storages, slip_id, 1) then
                        windower.add_to_chat(200, ('Storage Slip %s is in a bag PorterPacker cannot reach here (Mog Safe/Storage/Locker) - skipped %d storable item(s).'):format(slip_number, #items))
                    else
                        windower.add_to_chat(200, ('Consider getting Storage Slip %s - %d item(s) in your bags could be stored on it.'):format(slip_number, #items))
                    end
                end
            end

            if storable == 0 then
                break
            end
            if last_storable and storable >= last_storable then
                warning(('%d item(s) could not be stored (inventory full, or the Porter Moogle refused them) - stopping.'):format(storable))
                break
            end
            last_storable = storable

            for slip_id, items in pairs(all_items) do
                if #items > 1 and items[1].id == slip_id then
                    if abort_requested then
                        return false
                    end
                    -- pull this slip and its items into inventory
                    if space_available(0) ~= 0 then
                        -- LINKTRI MODIFICATION: only pay the settle delay when items actually moved
                        if retrieve_items(items, equippable_bags) > 0 then
                            coroutine.sleep(2)
                        end
                    end
                    -- LINKTRI MODIFICATION (v0.0.1.09): make sure the slip itself has landed
                    wait_for_inventory_item(slip_id, 3)
                    -- trade from a fresh inventory scan, not the snapshot above
                    local in_inventory = scan({0})[slip_id]
                    if in_inventory and #in_inventory > 1 and in_inventory[1].id == slip_id then
                        debug_log('DEBUG: continuous store - trading slip %d with %d items', slip_id, #in_inventory - 1)
                        if not trade(in_inventory) then
                            return false
                        end
                    end
                    return_slip(slip_id)
                end
            end
            requeue_retrieve()
        end
    end
    store = {}
    storing_items = false

    -- Phase 2: retrieve items, pulling slips from wherever they live
    if table.length(original_retrieve) ~= 0 then
        local last_remaining = nil
        for pass = 1, 80 do
            -- rebuild the queue from what is actually still stored, so 'remaining' is exact
            retrieve = {}
            requeue_retrieve()
            local remaining = table.length(retrieve)
            if remaining == 0 then
                break
            end
            if last_remaining and remaining >= last_remaining then
                break -- no progress last pass; the report below lists what is left
            end
            last_remaining = remaining

            -- make room, or stop cleanly if inventory is full
            if STOW_RETRIEVED and space_available(0) < 3 then
                coroutine.sleep(1)
                put_away_items(original_retrieve, bag_priority)
                coroutine.sleep(1)
            end
            if space_available(0) == 0 then
                warning('Inventory full - stopping retrieval.')
                break
            end

            local traded = false
            local inventory_full = false
            for slip_id, items in pairs(slips.get_player_items()) do
                if abort_requested then
                    return false
                end
                if items.n ~= 0 then
                    local needed = false
                    for _, item_id in ipairs(items) do
                        if retrieve[item_id] and not find_item(slips.default_storages, item_id, 1) then
                            needed = true
                            break
                        end
                    end
                    if needed then
                        if not find_item({0}, slip_id, 1) then
                            -- the slip takes a slot too; with one slot left nothing could come back
                            if space_available(0) < 2 then
                                inventory_full = true
                                break
                            end
                            local slip_item = find_item(slips.default_storages, slip_id, 1)
                            if slip_item then
                                retrieve_items({slip_item}, equippable_bags)
                            end
                        end
                        -- LINKTRI MODIFICATION (v0.0.1.09): wait for the slip to land (was a fixed
                        -- 1s sleep; a slip arriving later was neither traded nor returned)
                        local slip_item = wait_for_inventory_item(slip_id, 3)
                        if slip_item then
                            debug_log('DEBUG: continuous retrieve - trading slip %d', slip_id)
                            if not trade({slip_item}) then
                                return false
                            end
                            traded = true
                            return_slip(slip_id)
                        end
                    end
                end
            end
            if inventory_full then
                warning('Inventory full - stopping retrieval.')
                break
            end
            if not traded then
                break -- nothing reachable to trade; the report below lists what is left
            end
        end
    end

    -- LINKTRI MODIFICATION: final stow only when stowing is enabled and there was a retrieve list
    if STOW_RETRIEVED and table.length(original_retrieve) ~= 0 then
        coroutine.sleep(1)
        if put_away_items(original_retrieve, bag_priority) > 0 then
            coroutine.sleep(1)
        end
    end

    local left = still_stored()
    if #left > 0 then
        warning(('%d item(s) still stored: %s'):format(#left, table.concat(left, ', ')))
        notice('Free inventory space, or move their slips out of the Mog Safe/Storage/Locker, and run it again.')
    end

    debug_log('DEBUG: continuous_porter() completed')
    return not abort_requested -- a reset/zone during the last steps still counts as stopped early
end

-- LINKTRI MODIFICATION (v0.0.1.07): entry point for continuous mode. Records where each slip
-- lives, runs the passes, and - if the run stopped early - still puts any slip it pulled into
-- inventory back in its bag (an aborted run used to leave them sitting in inventory).
-- LINKTRI MODIFICATION (v0.0.1.09): slips were not always making it back. return_slip checked
-- inventory once, right after a trade, while the slip could still be locked by the Porter's
-- menu or in transit, and then silently did nothing; and nothing swept up slips after a run
-- that finished normally, or slips that started in inventory. Now each return waits for the
-- slip to settle and confirms the move, and every run ends with a sweep that sends every slip
-- in inventory home (its starting bag, else SLIP_HOME_BAG) and names any that couldn't go.
local function continuous_porter()
    if not find_npc('Porter Moogle') then
        return false
    end

    -- Record which bag each slip lives in so it can be put back afterwards
    local slip_home = {}
    for __, bag_id in ipairs(slip_bags) do
        for _, item in ipairs(windower.ffxi.get_items(bag_id)) do
            if slips.items[item.id] then
                slip_home[item.id] = bag_id
            end
        end
    end

    local function home_of(slip_id)
        return slip_home[slip_id] or SLIP_HOME_BAG
    end

    -- Return a slip from inventory to its home bag. Waits up to 3s for it to settle after a
    -- trade; failures are left for the final sweep, which reports them.
    local function return_slip(slip_id)
        local bag_id = home_of(slip_id)
        if bag_id then
            move_slip(slip_id, bag_id, 3)
        end
    end

    local finished = continuous_passes(return_slip)

    -- Final sweep (every run, finished or not): anything still in inventory goes home.
    local stuck = {}
    for _, item in ipairs(windower.ffxi.get_items(0)) do
        if slips.items[item.id] then
            local bag_id = home_of(item.id)
            if bag_id and not move_slip(item.id, bag_id, 3) then
                stuck[#stuck+1] = 'Storage Slip %s (%s)':format(slips.get_slip_number_by_id(item.id), bag_names[bag_id] or bag_id)
            end
        end
    end
    if #stuck > 0 then
        warning(('Could not put back %s - is the bag full? Move %s yourself.'):format(
            table.concat(stuck, ', '), #stuck == 1 and 'it' or 'them'))
    end
    return finished
end

local handled_commands = {
    store = S{'pack','store','p','repack','swap','r'},          -- LINKTRI MODIFICATION: added p/r short aliases from Gimlic's fork
    retrieve = S{'unpack','retrieve','u','repack','swap','r'},  -- LINKTRI MODIFICATION: added u/r short aliases from Gimlic's fork
    all = S{'all','a','continuous'},                            -- LINKTRI MODIFICATION: continuous mode triggers
    everything = S{'everything','ev'},                          -- LINKTRI MODIFICATION (v0.0.1.07): pack with no file filter
}

windower.register_event('addon command', function(...)
    local commands = {...}
    local player = windower.ffxi.get_player()
    commands[1] = commands[1] and commands[1]:lower()
    -- LINKTRI MODIFICATION: lowered copies of args 2/3 for the 'all' keyword check
    -- (commands[2] itself is left untouched where it names a file)
    local arg2 = commands[2] and commands[2]:lower()
    local arg3 = commands[3] and commands[3]:lower()

    if commands[1] == 'debug' then
        if DEBUG_MODE then
            notice('=== DEBUG INFO ===')
            notice('Current Zone: %d (%s)':format(windower.ffxi.get_info().zone, res.zones[windower.ffxi.get_info().zone].name))
            notice('Current State: %d':format(state))
            notice('Continuous Run Active: %s':format(tostring(running)))
            notice('Storing Items: %s':format(tostring(storing_items)))
            notice('Retrieve Items: %d':format(table.length(retrieve)))
            notice('Store Items: %d':format(table.length(store)))
            notice('')
            notice('=== DISCOVERED ZONES ===')
            for zone_id, menus in pairs(discovered_zones) do
                local zone_name = res.zones[zone_id] and res.zones[zone_id].name or 'Unknown'
                for menu_id in pairs(menus) do
                    local has_handler = events[zone_id] and events[zone_id][menu_id] ~= nil
                    notice('Zone %d (%s), Menu %d - Handler: %s':format(zone_id, zone_name, menu_id, tostring(has_handler)))
                end
            end
            notice('==================')
        else
            notice('Debug mode is currently OFF. To enable: Set DEBUG_MODE = true at the top of the file.')
        end
        return
    elseif commands[1] == 'debugon' then
        DEBUG_MODE = true
        notice('Debug mode ENABLED')
        return
    elseif commands[1] == 'debugoff' then
        DEBUG_MODE = false
        notice('Debug mode DISABLED')
        return
    elseif commands[1] == 'stow' then
        -- LINKTRI MODIFICATION (v0.0.1.10): toggle stowing retrieved gear into Wardrobes
        if arg2 == 'on' or arg2 == 'true' then
            STOW_RETRIEVED = true
        elseif arg2 == 'off' or arg2 == 'false' then
            STOW_RETRIEVED = false
        elseif arg2 == nil or arg2 == 'toggle' then
            STOW_RETRIEVED = not STOW_RETRIEVED
        elseif arg2 ~= 'status' then
            warning('Usage: //po stow [on|off|status]')
            return
        end
        if arg2 ~= 'status' then
            settings.stow_retrieved = STOW_RETRIEVED
            config.save(settings)
        end
        if STOW_RETRIEVED then
            notice('Stow ON: "all" unpack/repack moves retrieved gear into Wardrobes (7, 6, 5, 4, 3, 2, 1, 8).')
        else
            notice('Stow OFF: retrieved gear stays in inventory.')
        end
        if running then
            notice('A run is in progress; the new setting applies from its next trade.')
        end
    elseif commands[1] == 'craft' then
        -- LINKTRI MODIFICATION (v0.0.1.11): //po craft <name> unpacks that crafting list
        local wanted = arg2 or ''
        for _, name in pairs(CRAFT_KEYS) do
            if name:lower():sub(1, #wanted) == wanted and wanted ~= '' then
                windower.send_command('po unpack CRAFT_%s all':format(name))
                return
            end
        end
        warning('Usage: //po craft alchemy|bonecraft|clothcraft|cooking|fishing|goldsmithing|leathercraft|smithing|woodworking')
        return
    elseif commands[1] == 'reset' then
        -- LINKTRI MODIFICATION (v0.0.1.07): manual escape hatch for a stuck state
        reset_state()
        notice(running and 'Reset - the current run will stop at its next step.' or 'Reset - PorterPacker is idle.')
        return
    end

    if not player then
    elseif not commands[1] or commands[1] == 'help' then
        notice('Commands: command | alias [optional]')
        notice(' //porterpacker | //packer | //po')
        notice(' debug                                   - shows debug information and discovered zones (only when debug mode is on)')
        notice(' debugon                                 - enables debug mode')
        notice(' debugoff                                - disables debug mode')
        notice(' reset                                   - clears a stuck "busy" state and stops a running pass')
        notice(' export | exp [file] [all|a]             - exports storable items to a .lua file; "all" scans every accessible bag')
        notice(' pack | store | p [file] [all|a]         - stores current inventory items, if file is specified only items in the file will be stored')
        notice(' pack everything | ev                    - stores every storable item from inventory, Wardrobes and Satchel/Sack/Case (no file)')
        notice(' unpack | retrieve | u [file] [all|a]    - retrieves matching items in the file from a porter moogle. file defaults to Name_JOB.lua or JOB.lua')
        notice(' repack | swap | r [file] [all|a]        - stores inventory items not in the file and retrieves matching items. file defaults to Name_JOB.lua or JOB.lua')
        notice(' stow [on|off|status]                    - toggles moving retrieved gear into Wardrobes in "all" mode (now '..(STOW_RETRIEVED and 'ON' or 'OFF')..', saved)')
        notice(' "all" pulls slips from Satchel/Sack/Case and stores from Wardrobes; retrieved gear goes to Wardrobes only with stow on')
        notice(' unpack/repack finish by running //du lockstyle (job lockstyle set via DressUp) - LOCKSTYLE_AFTER_UNPACK')
        notice(' Keybinds: Ctrl+Alt+P = pack all | Ctrl+Alt+U = unpack all | Ctrl+Alt+R = repack all (edit KEYBINDS table to change)')
        notice(' Crafting: hold Ctrl+Alt+U and press A/B/C/K/F/G/L/S/W (or //po craft <name>) to unpack data/Name_CRAFT_<Craft>.lua; Ctrl+Alt+P packs it back first')
    elseif commands[1] == 'export' or commands[1] == 'exp' then
        local str = 'return {\n'
        -- LINKTRI MODIFICATION: 'export all' scans every accessible bag instead of just inventory
        local bags = {0}
        if (arg2 and handled_commands.all:contains(arg2)) or (arg3 and handled_commands.all:contains(arg3)) then
            bags = {0,1,2,4,5,6,7,8,9,10,11,12,13,14,15,16}
        end
        local exported = {} -- LINKTRI MODIFICATION (v0.0.1.07): one line per item, even if it is in several bags
        for __, bag_id in pairs(bags) do
            for _, item in ipairs(windower.ffxi.get_items(bag_id)) do
                if not exported[item.id] and slips.get_slip_id_by_item_id(item.id) and res.items[item.id] then
                    exported[item.id] = true
                    str = str .. '    "%s",\n':format(res.items[item.id].name)
                end
            end
        end
        str = str .. '}\n'
        local file_path = windower.addon_path .. '/data/'
        if not windower.dir_exists(file_path) then
            windower.create_dir(file_path)
        end
        if arg2 and handled_commands.all:contains(arg2) then
            commands[2] = 'export_%s_%s':format(player.name, player.main_job)
        else
            commands[2] = commands[2] or 'export_%s_%s':format(player.name, player.main_job)
        end
        local export = io.open(file_path .. commands[2] .. '.lua', "w")
        export:write(str)
        export:close()
        notice('exporting storable inventory to %s.lua':format(commands[2]))
    elseif running then
        -- LINKTRI MODIFICATION (v0.0.1.07): between trades 'state' is 0, so the state check
        -- below did not stop a second keybind press from starting a parallel run.
        notice('busy: a continuous run is already in progress (//po reset to stop it)')
    elseif state ~= 0 or player.status ~= 0 then
        notice('busy state: %d, status: %d':format(state, player.status))
    elseif (handled_commands.retrieve+handled_commands.store):contains(commands[1]) then
        local continuous
        if arg2 and handled_commands.everything:contains(arg2) then
            -- LINKTRI MODIFICATION (v0.0.1.07): 'pack everything' - continuous store, no file filter
            if handled_commands.retrieve:contains(commands[1]) then
                notice('"everything" only works with pack / store / p.')
                return
            end
            continuous = true
            store = {}
            retrieve = {}
        else
            -- LINKTRI MODIFICATION: detect continuous ("all") mode from arg 2 or 3
            continuous = (arg2 and handled_commands.all:contains(arg2)) or (arg3 and handled_commands.all:contains(arg3)) or false
            if commands[2] or handled_commands.retrieve:contains(commands[1]) then
                if arg2 and handled_commands.all:contains(arg2) then
                    commands[2] = player.main_job -- LINKTRI MODIFICATION: 'all' in the file slot means use the default file
                    -- LINKTRI MODIFICATION (v0.0.1.11): after a craft unpack, a plain 'pack all' packs the crafting gear
                    if active_craft and handled_commands.store:contains(commands[1]) then
                        commands[2] = active_craft
                        notice('Packing your crafting gear (%s) first. Ctrl+Alt+P again packs your job gear.':format(active_craft:sub(7)))
                    end
                else
                    commands[2] = commands[2] or player.main_job
                end
                -- LINKTRI MODIFICATION (v0.0.1.07): Name_JOB.lua first, then JOB.lua (was reversed)
                local item_ids = load_file('%s_%s':format(player.name, commands[2]), commands[2])
                if not item_ids then
                    return
                elseif handled_commands.retrieve:contains(commands[1]) then
                    retrieve = item_ids
                    debug_log('DEBUG: Set retrieve items count: %d', table.length(retrieve))
                else
                    store = item_ids
                    debug_log('DEBUG: Set store items count: %d', table.length(store))
                end
            end
        end
        storing_items = handled_commands.store:contains(commands[1])
        -- LINKTRI MODIFICATION (v0.0.1.08): unpack/repack should end with the job's lockstyle
        lockstyle_pending = handled_commands.retrieve:contains(commands[1]) and not (commands[2] and commands[2]:upper():find('^CRAFT_'))  -- v0.0.1.11: not for crafting lists
        local run_file = commands[2]
        debug_log('DEBUG: Starting porter_trade - storing_items: %s, continuous: %s', tostring(storing_items), tostring(continuous))
        if continuous then
            -- LINKTRI MODIFICATION (v0.0.1.07): guard + single cleanup point for every exit path
            running = true
            abort_requested = false
            local finished = continuous_porter()
            running = false
            abort_requested = false
            retrieve = {}
            original_retrieve = {}
            store = {}
            storing_items = false
            windower.add_to_chat(200, finished and 'Completed Movements' or 'Stopped early - see the messages above.')
            -- LINKTRI MODIFICATION (v0.0.1.08): only on a clean finish; a run cut short may be
            -- missing pieces of the set.
            -- LINKTRI MODIFICATION (v0.0.1.11): remember / forget the active crafting list
            if finished and run_file and run_file:upper():find('^CRAFT_') then
                if handled_commands.retrieve:contains(commands[1]) then
                    active_craft = run_file
                else
                    active_craft = nil
                end
            end
            if finished then
                finish_lockstyle()
            else
                lockstyle_pending = false
            end
        else
            porter_trade()
        end
    end
end)

-- LINKTRI MODIFICATION: register/release the continuous-mode keybinds with the addon lifecycle
windower.register_event('load', function()
    -- v0.0.1.11: Ctrl+Alt+P moved to the keyboard handler; clear binds left by older versions
    windower.send_command('unbind ^!u')
    windower.send_command('unbind ^!c')
    for key, command in pairs(KEYBINDS) do
        windower.send_command('bind %s %s':format(key, command))
    end
    debug_log('DEBUG: keybinds registered')
end)

-- LINKTRI MODIFICATION (v0.0.1.11): Ctrl+Alt+U handled here instead of a bind.
--   Hold Ctrl+Alt+U and press a craft letter -> unpack that craft's gear right away.
--   Let go of U without pressing a letter -> 'unpack all' (job file) right away.
-- The U and letter presses are blocked so they don't reach the game or chat.
local DIK_CTRL = {[0x1D] = true, [0x9D] = true}
local DIK_ALT = {[0x38] = true, [0xB8] = true}
local DIK_U = 0x16
windower.register_event('keyboard', function(dik, pressed, flags, blocked)
    if DIK_CTRL[dik] then combo.ctrl = pressed return end
    if DIK_ALT[dik] then combo.alt = pressed return end
    if dik == DIK_U then
        if pressed then
            if combo.key then return true end               -- key repeat while held
            if combo.ctrl and combo.alt and not blocked then
                combo.key = true
                combo.used = false
                return true
            end
        elseif combo.key then
            combo.key = false
            if not combo.used then windower.send_command('po unpack all') end
            return true
        end
        return
    end
    if combo.key and CRAFT_KEYS[dik] then
        if pressed and not combo.used then
            combo.used = true
            windower.send_command('po unpack CRAFT_%s all':format(CRAFT_KEYS[dik]))
        end
        return true
    end
end)

windower.register_event('unload', function()
    for key in pairs(KEYBINDS) do
        windower.send_command('unbind %s':format(key))
    end
end)
