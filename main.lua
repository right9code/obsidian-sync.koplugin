--[[--
Obsidian Sync plugin for KOReader.
Connect to a WebDAV server, choose local vault folders,
and bidirectionally sync notes/assets while ignoring .sdr folders.
@module koplugin.obsidian_sync
--]]--

local Dispatcher = require("dispatcher")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local settings = require("obsidian_sync_settings")
local triggers = require("obsidian_sync_triggers")
local runner = require("obsidian_sync_runner")
local sync = require("obsidian_sync_sync")
local ui = require("obsidian_sync_ui")
local T = require("ffi/util").template
local _ = require("gettext")

local ObsidianSync = WidgetContainer:extend{
    name = "obsidian_sync",
    is_doc_only = false,
}

function ObsidianSync:init()
    -- Perform database migration from old single-vault config to the new array structure if needed
    settings.migrate_legacy_if_needed()

    Dispatcher:registerAction("obsidian_sync_now", {
        category = "none",
        event = "ObsidianSyncNow",
        title = _("Obsidian sync all vaults now"),
        general = true,
    })

    -- Dynamically register gesture support for each existing vault
    local vaults = settings.get_vaults()
    for i, v in ipairs(vaults) do
        local action_name = "obsidian_sync_vault_" .. v.id
        Dispatcher:registerAction(action_name, {
            category = "none",
            event = "ObsidianSyncVault_" .. v.id,
            title = T(_("Sync vault: %1"), v.name),
            general = true,
        })
        -- Register event handler dynamically on this plugin instance
        local event_name = "onObsidianSyncVault_" .. v.id
        self[event_name] = function(this)
            settings.mark_auto_run()
            logger.info("obsidian_sync: trigger=manual_gesture vault_id=" .. v.id)
            this:doVaultSync({ vault = v })
            return true
        end
    end

    triggers.bind(self)
    self.ui.menu:registerToMainMenu(self)
    local ui_kind = (self.ui and self.ui.document) and "reader" or "filemanager"
    logger.dbg("obsidian_sync: init ui=" .. ui_kind)
    triggers.schedule_startup_sync()
end

local function event_toggle_row(text, event_key, help_text, separator)
    return {
        text = text,
        enabled_func = function() return settings.is_master_on() end,
        checked_func = function()
            return G_reader_settings:isTrue("obsidian_sync_" .. event_key)
        end,
        callback = function()
            G_reader_settings:flipNilOrFalse("obsidian_sync_" .. event_key)
        end,
        help_text = help_text,
        separator = separator,
    }
end

local function spin_setting_row(text_func, callback_fn, help_text)
    return {
        text_func = text_func,
        enabled_func = function() return settings.is_master_on() end,
        keep_menu_open = true,
        callback = callback_fn,
        help_text = help_text,
    }
end

function ObsidianSync:addToMainMenu(menu_items)
    menu_items.obsidian_sync = {
        text = _("Obsidian Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync all vaults now"),
                callback = function()
                    settings.mark_auto_run()
                    self:doVaultSync()
                end,
            },
            {
                text = _("Manage vaults"),
                keep_menu_open = true,
                callback = function() ui.show_vault_list(self) end,
            },
            {
                text = _("Auto sync triggers"),
                sub_item_table = {
                    {
                        text = _("Enable auto sync"),
                        checked_func = function()
                            return G_reader_settings:isTrue("obsidian_sync_master")
                        end,
                        callback = function()
                            G_reader_settings:flipNilOrFalse("obsidian_sync_master")
                        end,
                        help_text = _("Master switch for every automatic trigger below. Off: manual sync only. On: event toggles fire automatically."),
                        separator = true,
                    },
                    event_toggle_row(_("Sync vaults on startup"), "vault_on_startup",
                        _("Run vault sync once when KOReader starts. File-manager context only.")),
                    event_toggle_row(_("Sync vaults on wake"), "vault_on_resume",
                        _("Run vault sync after the device wakes from sleep. File-manager context only."),
                        true),
                    spin_setting_row(
                        function() return T(_("Auto sync cooldown: %1 s"), tostring(settings.get_cooldown())) end,
                        function() ui.set_cooldown() end,
                        _("Minimum seconds between auto-triggered full vault syncs (wake / startup). Manual syncs bypass this. 0 disables. Default 300 s.")),
                    spin_setting_row(
                        function()
                            local secs = settings.get_resume_settle()
                            if secs <= 0 then return _("Wake settle delay: 0 s (disabled)") end
                            return T(_("Wake settle delay: %1 s"), tostring(secs))
                        end,
                        function() ui.set_resume_settle() end,
                        _("How long to wait after the device wakes before starting an auto-sync. Default 15 s.")),
                    spin_setting_row(
                        function()
                            local cap = settings.get_battery_gate()
                            if cap <= 0 then return _("Battery safety gate: 0% (disabled)") end
                            return T(_("Battery safety gate: %1%"), tostring(cap))
                        end,
                        function() ui.set_battery_gate() end,
                        _("Skip auto-syncing if battery capacity is below this percentage. Manual syncs bypass this. Default 15%.")),
                },
            },
            {
                text_func = function()
                    local sz = settings.get_max_file_size()
                    if sz <= 0 then return _("Max file size: Unlimited") end
                    return T(_("Max file size: %1 MB"), tostring(sz))
                end,
                keep_menu_open = true,
                callback = function() ui.set_max_file_size() end,
                help_text = _("Exclude files larger than this size in MB from syncing. Default Unlimited."),
            },
            {
                text = _("View sync history"),
                keep_menu_open = true,
                callback = function() ui.show_sync_history() end,
            },
            {
                text = _("Help"),
                keep_menu_open = true,
                callback = function() ui.show_help() end,
            },
        },
    }
end

function ObsidianSync:onObsidianSyncNow()
    settings.mark_auto_run()
    logger.info("obsidian_sync: trigger=manual_gesture_all")
    self:doVaultSync()
    return true
end

function ObsidianSync:onResume()
    triggers.on_resume()
end

function ObsidianSync:onSuspend()
    triggers.on_suspend()
end

--- Internal runner helper for a single vault sync
local function sync_single_vault_internal(self, vault, is_auto, turn_off_wifi, silent_mode, on_done)
    local server_url = vault.server_url or ""
    if type(server_url) == "string" then
        server_url = server_url:gsub("^%s+", ""):gsub("%s+$", "")
    else
        server_url = ""
    end
    local username = vault.username or ""
    local password = vault.password or ""
    local vault_folder = vault.vault_folder or ""
    local file_extensions = vault.file_extensions or ""
    local excluded_folders = vault.excluded_folders or ""
    local sync_direction = vault.sync_direction or "both"
    local conflict_strategy = vault.conflict_strategy or "interactive"
    local max_file_size = settings.get_max_file_size()

    if vault_folder == "" or server_url == "" then
        logger.warn(string.format("obsidian_sync: vault '%s' missing folder or server config, skipping.", vault.name))
        if not silent_mode then
            UIManager:show(InfoMessage:new{
                text = T(_("Vault '%1' is not fully configured. Skipping sync."), vault.name),
                timeout = 3
            })
        end
        if on_done then on_done() end
        return
    end

    local ctx = {
        vault_id = vault.id,
        server_url = server_url,
        username = username,
        password = password,
        local_folder = vault_folder,
        file_extensions = file_extensions,
        excluded_folders = excluded_folders,
        sync_direction = sync_direction,
        conflict_strategy = conflict_strategy,
        max_file_size = max_file_size,
        is_auto = is_auto,
        turn_off_wifi = turn_off_wifi,
        silent_mode = silent_mode,
        on_done = on_done,
    }

    logger.info(string.format("obsidian_sync: starting sync for vault '%s', id=%s, auto=%s", vault.name, vault.id, tostring(is_auto == true)))
    runner.run_planned(
        function(c)
            return sync.plan(c.server_url, c.username, c.password,
                c.local_folder, c.file_extensions, c.excluded_folders,
                c.sync_direction, c.vault_id, c.max_file_size, c.conflict_strategy)
        end,
        ctx,
        {
            silent_mode = silent_mode,
            syncing_text = T(_("Syncing vault: %1…"), vault.name),
            summary_prefix = T(_("Sync complete for vault: %1."), vault.name),
            plan_failure_label = T(_("vault sync: %1"), vault.name),
            plan_failure_prefix = T(_("Sync failed for %1: %2"), vault.name, "%1"),
            on_done = function()
                -- Update last sync time on success
                settings.update_vault(vault.id, { last_sync_at = os.time() })
                if on_done then on_done() end
            end,
            log_done = function(stats)
                logger.info(string.format(
                    "obsidian_sync: vault '%s' sync done downloaded=%d uploaded=%d unchanged=%d baselined=%d conflicts_skipped=%d failed=%d",
                    vault.name, stats.downloaded, stats.uploaded, stats.unchanged, stats.baselined,
                    stats.conflicts_skipped, stats.failed))
            end,
        }
    )
end

function ObsidianSync:doVaultSync(opts)
    opts = opts or {}
    local is_auto = opts.is_auto
    local turn_off_wifi = opts.turn_off_wifi
    local silent_mode = opts.silent_mode == true
    local on_done = opts.on_done

    if triggers.check_in_flight("vault sync", not is_auto) then
        if on_done then on_done() end
        return
    end

    -- 0. Battery safety gate (for auto syncs)
    if is_auto then
        local battery_gate = settings.get_battery_gate()
        if battery_gate > 0 then
            local ok_dev, Device = pcall(require, "device")
            if ok_dev and Device and Device.powerd and Device.powerd.getCapacity then
                local level = Device.powerd:getCapacity()
                if type(level) == "number" and level < battery_gate then
                    logger.dbg(string.format(
                        "obsidian_sync: auto-sync skip reason=low_battery level=%d gate=%d",
                        level, battery_gate))
                    if on_done then on_done() end
                    return
                end
            end
        end
    end

    -- 1. Ensure Wi-Fi is on
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.isWifiOn and not NetworkMgr:isWifiOn() then
        if is_auto then
            logger.dbg("obsidian_sync: sync skip reason=offline (auto)")
            if on_done then on_done() end
            return
        end
        UIManager:show(ConfirmBox:new{
            text = _("WiFi is not enabled. Turn on WiFi now?"),
            ok_text = _("Turn on WiFi"),
            ok_callback = function()
                NetworkMgr:turnOnWifi(function()
                    self:doVaultSync({ is_auto = is_auto, turn_off_wifi = true })
                end)
            end,
        })
        return
    end

    -- 2. Determine vaults to sync
    local vaults_to_sync = {}
    if opts.vault then
        table.insert(vaults_to_sync, opts.vault)
    else
        vaults_to_sync = settings.get_enabled_vaults()
    end

    if #vaults_to_sync == 0 then
        if not silent_mode then
            UIManager:show(InfoMessage:new{
                text = _("No enabled vaults configured to sync."),
                timeout = 2
            })
        end
        if on_done then on_done() end
        return
    end

    -- 3. Run vaults sync sequentially using a helper function chain
    local function run_chain(idx)
        if idx > #vaults_to_sync then
            -- Reached end of the chain
            if on_done then on_done() end
            return
        end

        local vault = vaults_to_sync[idx]
        -- Auto sync or silent mode check
        if not vault.enabled and not opts.vault then
            -- Skip if disabled and not individually selected
            run_chain(idx + 1)
            return
        end

        -- Call internal sync runner
        sync_single_vault_internal(
            self,
            vault,
            is_auto,
            turn_off_wifi and (idx == #vaults_to_sync), -- Only turn off wifi on the very last vault
            silent_mode,
            function()
                run_chain(idx + 1)
            end
        )
    end

    run_chain(1)
end

function ObsidianSync:maybeRunVaultAutoSync(opts)
    opts = opts or {}
    local function done() if opts.on_done then opts.on_done() end end
    if self.ui.document then
        logger.dbg("obsidian_sync: auto-sync skip reason=reader-context")
        return done()
    end
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.isOnline and not NetworkMgr:isOnline() then
        logger.dbg("obsidian_sync: auto-sync skip reason=offline")
        return done()
    end
    self:doVaultSync({
        is_auto = true,
        silent_mode = opts.silent_mode,
        on_done = opts.on_done,
    })
end

return ObsidianSync
