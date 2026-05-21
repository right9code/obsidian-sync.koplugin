--[[--
Configuration surface for the Obsidian Sync plugin.
Supports multiple vaults, each with its own credentials and filters.
--]]--

local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local logger = require("logger")

local STATE_FILE_PATH = DataStorage:getSettingsDir() .. "/obsidian_sync_state.lua"

local DEFAULT_COOLDOWN = 300
local COOLDOWN_MIN = 0
local COOLDOWN_MAX = 1800
local COOLDOWN_STEP = 30

local DEFAULT_RESUME_SETTLE = 15
local RESUME_SETTLE_MIN = 0
local RESUME_SETTLE_MAX = 60
local RESUME_SETTLE_STEP = 5

local DEFAULT_BATTERY_GATE = 15
local BATTERY_GATE_MIN = 0
local BATTERY_GATE_MAX = 100
local BATTERY_GATE_STEP = 5

local DEFAULT_MAX_FILE_SIZE = 0  -- 0 = unlimited (in MB)
local MAX_FILE_SIZE_MIN = 0
local MAX_FILE_SIZE_MAX = 100
local MAX_FILE_SIZE_STEP = 1

local MAX_SYNC_HISTORY = 5

local VAULTS_KEY = "obsidian_sync_vaults"

local function bounded(value, lo, hi, default)
    if type(value) ~= "number" then return default end
    if value < lo then return lo end
    if value > hi then return hi end
    return value
end

local function get_cooldown()
    local v = G_reader_settings and G_reader_settings:readSetting("obsidian_sync_cooldown_seconds")
    return bounded(v, COOLDOWN_MIN, COOLDOWN_MAX, DEFAULT_COOLDOWN)
end

local function get_resume_settle()
    local v = G_reader_settings and G_reader_settings:readSetting("obsidian_sync_resume_settle_seconds")
    return bounded(v, RESUME_SETTLE_MIN, RESUME_SETTLE_MAX, DEFAULT_RESUME_SETTLE)
end

local function get_battery_gate()
    local v = G_reader_settings and G_reader_settings:readSetting("obsidian_sync_battery_gate")
    return bounded(v, BATTERY_GATE_MIN, BATTERY_GATE_MAX, DEFAULT_BATTERY_GATE)
end

local function get_max_file_size()
    local v = G_reader_settings and G_reader_settings:readSetting("obsidian_sync_max_file_size")
    return bounded(v, MAX_FILE_SIZE_MIN, MAX_FILE_SIZE_MAX, DEFAULT_MAX_FILE_SIZE)
end

local function get(key, default)
    if not G_reader_settings then return default end
    if not G_reader_settings:has("obsidian_sync_" .. key) then return default end
    return G_reader_settings:readSetting("obsidian_sync_" .. key)
end

local function save(key, value)
    if G_reader_settings then
        G_reader_settings:saveSetting("obsidian_sync_" .. key, value)
    end
end

-- Master gate: when off, no auto trigger (startup, Resume) does anything.
local function is_master_on()
    return G_reader_settings and G_reader_settings:isTrue("obsidian_sync_master")
end

-- Per-event toggle, gated by the master.
local function event_enabled(event_key)
    if not is_master_on() then return false end
    return G_reader_settings:isTrue("obsidian_sync_" .. event_key)
end

local function read_state(key)
    local s = LuaSettings:open(STATE_FILE_PATH)
    return s:readSetting(key)
end

local function write_state(updates)
    local s = LuaSettings:open(STATE_FILE_PATH)
    for k, v in pairs(updates) do
        s:saveSetting(k, v)
    end
    s:flush()
end

local function read_timestamp(key)
    local v = read_state(key)
    return (type(v) == "number") and v or 0
end

local function should_run_auto()
    local cooldown = get_cooldown()
    if cooldown <= 0 then return true end
    return os.time() - read_timestamp("last_auto_run_at") >= cooldown
end

local function mark_auto_run()
    write_state({ last_auto_run_at = os.time() })
end

-- ========== Multi-vault support ==========

local function generate_vault_id()
    return "v" .. tostring(os.time()) .. tostring(math.random(100, 999))
end

--- Get the vaults array from settings. Always returns a table (possibly empty).
local function get_vaults()
    if not G_reader_settings then return {} end
    local vaults = G_reader_settings:readSetting(VAULTS_KEY)
    if type(vaults) ~= "table" then return {} end
    return vaults
end

--- Persist the full vaults array.
local function save_vaults(vaults)
    if G_reader_settings then
        G_reader_settings:saveSetting(VAULTS_KEY, vaults)
    end
end

--- Find a vault by its ID. Returns vault table and its index, or nil.
local function get_vault(id)
    local vaults = get_vaults()
    for i, v in ipairs(vaults) do
        if v.id == id then return v, i end
    end
    return nil
end

--- Add a new vault to the array.
local function add_vault(vault)
    local vaults = get_vaults()
    if not vault.id then vault.id = generate_vault_id() end
    table.insert(vaults, vault)
    save_vaults(vaults)
    return vault
end

--- Update fields of an existing vault by ID.
local function update_vault(id, updates)
    local vaults = get_vaults()
    for i, v in ipairs(vaults) do
        if v.id == id then
            for k, val in pairs(updates) do
                v[k] = val
            end
            vaults[i] = v
            save_vaults(vaults)
            return v
        end
    end
    return nil
end

--- Delete a vault by ID.
local function delete_vault(id)
    local vaults = get_vaults()
    for i, v in ipairs(vaults) do
        if v.id == id then
            table.remove(vaults, i)
            save_vaults(vaults)
            return true
        end
    end
    return false
end

--- Create a default vault template.
local function new_vault_template()
    return {
        id = generate_vault_id(),
        name = "",
        server_url = "",
        username = "",
        password = "",
        vault_folder = "",
        file_extensions = "",
        excluded_folders = "",
        sync_direction = "both",
        conflict_strategy = "interactive",
        enabled = true,
        last_sync_at = 0,
    }
end

--- Migrate legacy flat-key config into the new vaults array.
-- Only runs once: when flat keys exist but the vaults array does not.
local function migrate_legacy_if_needed()
    if not G_reader_settings then return end
    local vaults = G_reader_settings:readSetting(VAULTS_KEY)
    if type(vaults) == "table" and #vaults > 0 then
        return -- already migrated
    end

    local server_url = G_reader_settings:readSetting("obsidian_sync_server_url")
    if not server_url or server_url == "" then
        return -- nothing to migrate
    end

    logger.info("obsidian_sync: migrating legacy single-vault config to multi-vault array")

    local vault = {
        id = generate_vault_id(),
        name = "My Vault",
        server_url = server_url or "",
        username = G_reader_settings:readSetting("obsidian_sync_username") or "",
        password = G_reader_settings:readSetting("obsidian_sync_password") or "",
        vault_folder = G_reader_settings:readSetting("obsidian_sync_vault_folder") or "",
        file_extensions = G_reader_settings:readSetting("obsidian_sync_file_extensions") or "",
        excluded_folders = "",
        sync_direction = "both",
        enabled = true,
        last_sync_at = 0,
    }

    save_vaults({ vault })

    -- Also migrate the sync state cache from "files" to "vault_<id>_files"
    local state = LuaSettings:open(STATE_FILE_PATH)
    local old_files = state:readSetting("files")
    if type(old_files) == "table" then
        state:saveSetting("vault_" .. vault.id .. "_files", old_files)
        state:delSetting("files")
        state:flush()
    end

    -- Clean up legacy flat keys
    G_reader_settings:delSetting("obsidian_sync_server_url")
    G_reader_settings:delSetting("obsidian_sync_username")
    G_reader_settings:delSetting("obsidian_sync_password")
    G_reader_settings:delSetting("obsidian_sync_vault_folder")
    G_reader_settings:delSetting("obsidian_sync_file_extensions")

    logger.info("obsidian_sync: migration complete, vault id=" .. vault.id)
end

--- Get enabled vaults only.
local function get_enabled_vaults()
    local all = get_vaults()
    local enabled = {}
    for i, v in ipairs(all) do
        if v.enabled ~= false then
            table.insert(enabled, v)
        end
    end
    return enabled
end

-- ========== Sync history log ==========

--- Append a sync run record to the history log (max MAX_SYNC_HISTORY entries).
local function append_sync_history(entry)
    local s = LuaSettings:open(STATE_FILE_PATH)
    local history = s:readSetting("sync_history")
    if type(history) ~= "table" then history = {} end
    table.insert(history, entry)
    while #history > MAX_SYNC_HISTORY do
        table.remove(history, 1)
    end
    s:saveSetting("sync_history", history)
    s:flush()
end

--- Read the sync history log.
local function get_sync_history()
    local s = LuaSettings:open(STATE_FILE_PATH)
    local history = s:readSetting("sync_history")
    if type(history) ~= "table" then return {} end
    return history
end

return {
    DEFAULT_COOLDOWN = DEFAULT_COOLDOWN,
    COOLDOWN_MIN = COOLDOWN_MIN,
    COOLDOWN_MAX = COOLDOWN_MAX,
    COOLDOWN_STEP = COOLDOWN_STEP,
    DEFAULT_RESUME_SETTLE = DEFAULT_RESUME_SETTLE,
    RESUME_SETTLE_MIN = RESUME_SETTLE_MIN,
    RESUME_SETTLE_MAX = RESUME_SETTLE_MAX,
    RESUME_SETTLE_STEP = RESUME_SETTLE_STEP,
    DEFAULT_BATTERY_GATE = DEFAULT_BATTERY_GATE,
    BATTERY_GATE_MIN = BATTERY_GATE_MIN,
    BATTERY_GATE_MAX = BATTERY_GATE_MAX,
    BATTERY_GATE_STEP = BATTERY_GATE_STEP,
    DEFAULT_MAX_FILE_SIZE = DEFAULT_MAX_FILE_SIZE,
    MAX_FILE_SIZE_MIN = MAX_FILE_SIZE_MIN,
    MAX_FILE_SIZE_MAX = MAX_FILE_SIZE_MAX,
    MAX_FILE_SIZE_STEP = MAX_FILE_SIZE_STEP,
    get_cooldown = get_cooldown,
    get_resume_settle = get_resume_settle,
    get_battery_gate = get_battery_gate,
    get_max_file_size = get_max_file_size,
    get = get,
    save = save,
    is_master_on = is_master_on,
    event_enabled = event_enabled,
    should_run_auto = should_run_auto,
    mark_auto_run = mark_auto_run,
    -- Multi-vault
    generate_vault_id = generate_vault_id,
    get_vaults = get_vaults,
    save_vaults = save_vaults,
    get_vault = get_vault,
    add_vault = add_vault,
    update_vault = update_vault,
    delete_vault = delete_vault,
    new_vault_template = new_vault_template,
    migrate_legacy_if_needed = migrate_legacy_if_needed,
    get_enabled_vaults = get_enabled_vaults,
    -- Sync history
    append_sync_history = append_sync_history,
    get_sync_history = get_sync_history,
}
