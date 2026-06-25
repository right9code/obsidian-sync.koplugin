--[[--
Settings dialogs and help text for the Obsidian Sync plugin.
Supports multi-vault selection, configuration editor, and help text.
--]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local TextViewer = require("ui/widget/textviewer")
local SpinWidget = require("ui/widget/spinwidget")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
local ConfirmBox = require("ui/widget/confirmbox")
local settings = require("obsidian_sync_settings")
local T = require("ffi/util").template
local _ = require("gettext")

-- Forward declarations of UI dialog chains
local show_vault_list
local show_vault_editor
local edit_vault_name
local edit_vault_webdav
local edit_vault_folder
local edit_vault_extensions
local edit_vault_exclusions
local import_from_cloud_storage

-- ---------- Vault Name Editor ----------

function edit_vault_name(plugin, vault_id, on_done)
    local vault = settings.get_vault(vault_id)
    if not vault then return end

    local dref = {}
    dref[1] = MultiInputDialog:new{
        title = _("Vault Name"),
        fields = {
            { text = vault.name or "", hint = _("Enter vault name"), input_type = "string" },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dref[1]) end },
                { text = _("Save"), callback = function()
                    local d = dref[1]
                    if not d then return end
                    local fields = d:getFields()
                    local new_name = (fields and fields[1]) and tostring(fields[1]):gsub("^%s+", ""):gsub("%s+$", "") or ""
                    if new_name == "" then new_name = "Unnamed Vault" end
                    settings.update_vault(vault_id, { name = new_name })
                    UIManager:close(d)
                    if on_done then on_done() end
                end }
            }
        }
    }
    UIManager:show(dref[1])
    if dref[1].onShowKeyboard then dref[1]:onShowKeyboard() end
end

-- ---------- WebDAV Server Editor ----------

function edit_vault_webdav(plugin, vault_id, on_done)
    local vault = settings.get_vault(vault_id)
    if not vault then return end

    local text_info = _("Server address must be of the form http(s)://domain.name/path\n(e.g. https://example.com/webdav).\nUsername and password are optional.")
    local addr = vault.server_url or ""
    local user = vault.username or ""
    local pass = vault.password or ""

    local dref = {}
    dref[1] = MultiInputDialog:new{
        title = T(_("WebDAV for %1"), vault.name),
        fields = {
            { text = addr, hint = _("Server address (e.g. https://example.com/webdav)"), input_type = "string" },
            { text = user, hint = _("Username (optional)"), input_type = "string" },
            { text = pass, hint = _("Password (optional)"), input_type = "string" },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dref[1]) end },
                { text = _("Import"), callback = function()
                    UIManager:close(dref[1])
                    import_from_cloud_storage(plugin, vault_id, on_done)
                end },
                { text = _("Info"), callback = function() UIManager:show(InfoMessage:new{ text = text_info }) end },
                { text = _("Save"), callback = function()
                    local d = dref[1]
                    if not d then return end
                    local fields = d:getFields()
                    local a = (fields and fields[1]) and tostring(fields[1]) or ""
                    local u = (fields and fields[2]) and tostring(fields[2]) or ""
                    local p = (fields and fields[3]) and tostring(fields[3]) or ""
                    local webdav = require("obsidian_sync_webdav")
                    a = a:gsub("^%s+", ""):gsub("%s+$", "")
                    if a ~= "" and not webdav.url_has_host(a) then
                        UIManager:show(InfoMessage:new{
                            text = _("Server URL must include a host (e.g. https://example.com/webdav)."),
                        })
                        return
                    end
                    settings.update_vault(vault_id, {
                        server_url = a,
                        username = u,
                        password = p,
                    })
                    UIManager:close(d)
                    if on_done then on_done() end
                end }
            }
        }
    }
    UIManager:show(dref[1])
    if dref[1].onShowKeyboard then dref[1]:onShowKeyboard() end
end

-- ---------- Local Vault Folder Editor ----------

function edit_vault_folder(plugin, vault_id, on_done)
    local vault = settings.get_vault(vault_id)
    if not vault then return end

    local current = vault.vault_folder or ""
    if current == "" then current = nil end
    local initial_dir = current
    if not initial_dir or initial_dir == "" then
        local ok_dev, Device = pcall(require, "device")
        if ok_dev and Device and Device.home_dir then
            initial_dir = Device.home_dir
        end
    end

    local PathChooser = require("ui/widget/pathchooser")
    local path_chooser
    path_chooser = PathChooser:new{
        select_file = false,
        show_files = false,
        path = initial_dir,
        onConfirm = function(dir_path)
            if dir_path and dir_path ~= "" then
                settings.update_vault(vault_id, { vault_folder = dir_path })
            end
            UIManager:close(path_chooser)
            if on_done then on_done() end
        end,
    }
    UIManager:show(path_chooser)
end

-- ---------- File Extensions Editor ----------

function edit_vault_extensions(plugin, vault_id, on_done)
    local vault = settings.get_vault(vault_id)
    if not vault then return end

    local current = vault.file_extensions or ""
    local dref = {}
    dref[1] = MultiInputDialog:new{
        title = _("File Extensions"),
        fields = {
            {
                text = current,
                hint = _("Empty = all vault files. e.g. md, png, svg"),
                input_type = "string",
            },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dref[1]) end },
                { text = _("OK"), callback = function()
                    local d = dref[1]
                    if not d then return end
                    local fields = d:getFields()
                    local exts = (fields and fields[1]) or ""
                    settings.update_vault(vault_id, { file_extensions = exts })
                    UIManager:close(d)
                    if on_done then on_done() end
                end }
            }
        }
    }
    UIManager:show(dref[1])
    if dref[1].onShowKeyboard then dref[1]:onShowKeyboard() end
end

-- ---------- Folder Exclusions Editor ----------

function edit_vault_exclusions(plugin, vault_id, on_done)
    local vault = settings.get_vault(vault_id)
    if not vault then return end

    local current = vault.excluded_folders or ""
    local dref = {}
    dref[1] = MultiInputDialog:new{
        title = _("Excluded Folders"),
        fields = {
            {
                text = current,
                hint = _("Comma-separated. e.g. .obsidian, .trash, archive"),
                input_type = "string",
            },
        },
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dref[1]) end },
                { text = _("OK"), callback = function()
                    local d = dref[1]
                    if not d then return end
                    local fields = d:getFields()
                    local excl = (fields and fields[1]) or ""
                    settings.update_vault(vault_id, { excluded_folders = excl })
                    UIManager:close(d)
                    if on_done then on_done() end
                end }
            }
        }
    }
    UIManager:show(dref[1])
    if dref[1].onShowKeyboard then dref[1]:onShowKeyboard() end
end

-- ---------- Individual Vault Editor Menu ----------

function show_vault_editor(plugin, vault_id, on_parent_refresh)
    local function draw_editor()
        local vault = settings.get_vault(vault_id)
        if not vault then
            if on_parent_refresh then on_parent_refresh() end
            return
        end

        local current_direction = vault.sync_direction or "both"
        local direction_labels = {
            both = _("Bidirectional (Both)"),
            download = _("Download only (Remote -> Local)"),
            upload = _("Upload only (Local -> Remote)"),
        }

        local current_strategy = vault.conflict_strategy or "interactive"
        local strategy_labels = {
            interactive = _("Interactive (Prompt)"),
            prefer_local = _("Prefer Local (Overwrite remote)"),
            prefer_remote = _("Prefer Remote (Overwrite local)"),
            keep_both = _("Keep both copies"),
        }

        local is_enabled = vault.enabled ~= false
        local enabled_label = is_enabled and _("Enabled (Yes)") or _("Enabled (No)")

        local dialog
        local refresh = function()
            UIManager:close(dialog)
            draw_editor()
        end

        dialog = ButtonDialogTitle:new{
            title = T(_("Edit Vault: %1"), vault.name),
            buttons = {
                -- Row 1: Name & Status
                {
                    { text = T(_("Name: %1"), vault.name), callback = function() edit_vault_name(plugin, vault_id, refresh) end },
                    { text = enabled_label, callback = function()
                        settings.update_vault(vault_id, { enabled = not is_enabled })
                        refresh()
                    end },
                },
                -- Row 2: Folder
                {
                    {
                        text = T(_("Folder: %1"), (vault.vault_folder ~= "" and vault.vault_folder or _("Not Set"))),
                        callback = function() edit_vault_folder(plugin, vault_id, refresh) end
                    },
                },
                -- Row 3: Server
                {
                    {
                        text = T(_("WebDAV Server: %1"), (vault.server_url ~= "" and vault.server_url or _("Not Set"))),
                        callback = function() edit_vault_webdav(plugin, vault_id, refresh) end
                    },
                },
                -- Row 4: File Extension Filter
                {
                    {
                        text = T(_("Sync Formats: %1"), (vault.file_extensions ~= "" and vault.file_extensions or _("All Files"))),
                        callback = function() edit_vault_extensions(plugin, vault_id, refresh) end
                    },
                },
                -- Row 5: Excluded Folders
                {
                    {
                        text = T(_("Excluded Folders: %1"), (vault.excluded_folders ~= "" and vault.excluded_folders or _("None"))),
                        callback = function() edit_vault_exclusions(plugin, vault_id, refresh) end
                    },
                },
                -- Row 6: Sync Direction
                {
                    {
                        text = T(_("Direction: %1"), direction_labels[current_direction]),
                        callback = function()
                            local next_dir = "both"
                            if current_direction == "both" then
                                next_dir = "download"
                            elseif current_direction == "download" then
                                next_dir = "upload"
                            end
                            settings.update_vault(vault_id, { sync_direction = next_dir })
                            refresh()
                        end
                    },
                },
                -- Row 7: Conflict Strategy
                {
                    {
                        text = T(_("Conflict Strategy: %1"), strategy_labels[current_strategy]),
                        callback = function()
                            local next_strat = "interactive"
                            if current_strategy == "interactive" then
                                next_strat = "prefer_local"
                            elseif current_strategy == "prefer_local" then
                                next_strat = "prefer_remote"
                            elseif current_strategy == "prefer_remote" then
                                next_strat = "keep_both"
                            end
                            settings.update_vault(vault_id, { conflict_strategy = next_strat })
                            refresh()
                        end
                    },
                },
                -- Row 8: Actions
                {
                    {
                        text = _("Sync This Vault Now"),
                        callback = function()
                            UIManager:close(dialog)
                            plugin:doVaultSync({ vault = vault })
                        end
                    },
                    {
                        text = _("Delete Vault"),
                        callback = function()
                            local confirm
                            confirm = ConfirmBox:new{
                                text = T(_("Are you sure you want to delete vault '%1'?"), vault.name),
                                ok_text = _("Delete"),
                                ok_callback = function()
                                    settings.delete_vault(vault_id)
                                    UIManager:close(confirm)
                                    UIManager:close(dialog)
                                    if on_parent_refresh then on_parent_refresh() end
                                end,
                                cancel_callback = function()
                                    UIManager:close(confirm)
                                end,
                            }
                            UIManager:show(confirm)
                        end
                    },
                },
                -- Close Button
                {
                    {
                        text = _("Back to Vault List"),
                        callback = function()
                            UIManager:close(dialog)
                            if on_parent_refresh then on_parent_refresh() end
                        end
                    }
                }
            }
        }
        UIManager:show(dialog)
    end
    draw_editor()
end

-- ---------- Vault List Manager ----------

function show_vault_list(plugin)
    local function draw_list()
        local vaults = settings.get_vaults()
        local buttons = {}

        local refresh = function()
            draw_list()
        end

        for i, v in ipairs(vaults) do
            local status_indicator = v.enabled ~= false and "✅ " or "⏸ "
            local last_sync_lbl = _("never")
            if v.last_sync_at and v.last_sync_at > 0 then
                last_sync_lbl = os.date("%Y-%m-%d %H:%M", v.last_sync_at)
            end
            local label = string.format("%s%s (%s)", status_indicator, v.name ~= "" and v.name or "Vault " .. i, last_sync_lbl)

            table.insert(buttons, {
                {
                    text = label,
                    callback = function()
                        -- Close list and open editor
                        show_vault_editor(plugin, v.id, refresh)
                    end
                }
            })
        end

        -- Add option rows
        table.insert(buttons, {
            {
                text = _("+ Add New Vault"),
                callback = function()
                    local t = settings.new_vault_template()
                    t.name = _("New Vault ") .. tostring(#vaults + 1)
                    settings.add_vault(t)
                    show_vault_editor(plugin, t.id, refresh)
                end
            }
        })

        if #vaults > 0 then
            table.insert(buttons, {
                {
                    text = _("Sync All Enabled Vaults"),
                    callback = function()
                        plugin:doVaultSync()
                    end
                }
            })
        end

        table.insert(buttons, {
            {
                text = _("View Sync History"),
                callback = function()
                    show_sync_history()
                end
            }
        })

        local dialog
        table.insert(buttons, {
            {
                text = _("Close"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end
            }
        })

        dialog = ButtonDialogTitle:new{
            title = _("Obsidian Vaults Manager"),
            buttons = buttons
        }
        UIManager:show(dialog)
    end
    draw_list()
end

-- ---------- Cloud Storage Import wrapper for specific vault ----------

local function apply_cloud_storage_entry(plugin, vault_id, server, on_done)
    local server_url = (server.address or ""):gsub("/+$", "")
    local start = server.url or ""
    if start ~= "" then
        if not start:match("^/") then start = "/" .. start end
        server_url = server_url .. start
    end

    settings.update_vault(vault_id, {
        server_url = server_url,
        username = server.username or "",
        password = server.password or "",
    })

    local label = (server.name and server.name ~= "") and server.name or (server.address or "")
    UIManager:show(InfoMessage:new{
        text = T(_("Imported WebDAV server '%1'."), label),
    })
    if on_done then on_done() end
end

function import_from_cloud_storage(plugin, vault_id, on_done)
    local handler = function(server)
        if not server then return end
        if server.type ~= "webdav" then
            UIManager:show(InfoMessage:new{
                text = _("Please pick a WebDAV server (other server types are not supported)."),
            })
            return
        end
        apply_cloud_storage_entry(plugin, vault_id, server, on_done)
    end
    local cs = plugin.ui.cloudstorage
    if cs and cs.onShowCloudStorageList then
        cs:onShowCloudStorageList(handler)
        return
    end
    local ok, SyncService = pcall(require, "frontend/apps/cloudstorage/syncservice")
    if ok and SyncService then
        local picker = SyncService:new{}
        picker.onClose = function(this) UIManager:close(this) end
        picker.onConfirm = handler
        UIManager:show(picker)
        return
    end
    UIManager:show(InfoMessage:new{
        text = _("KOReader's Cloud storage feature is not available."),
    })
end

-- ---------- Cooldown and Delay (global settings) ----------

local function make_spin_setting(spec)
    local current = spec.get_current()
    UIManager:show(SpinWidget:new{
        title_text = spec.title,
        info_text = spec.info,
        value = current,
        value_min = spec.min,
        value_max = spec.max,
        value_step = spec.step,
        value_hold_step = spec.hold_step or (spec.step * 2),
        default_value = spec.default,
        ok_text = _("Set"),
        callback = function(spin)
            G_reader_settings:saveSetting(spec.setting_key, spin.value)
            if spec.on_set then spec.on_set(spin.value) end
        end,
    })
end

local function set_cooldown()
    make_spin_setting({
        title = _("Auto sync cooldown (seconds)"),
        info = _("Minimum seconds between auto-triggered vault syncs (device wake, KOReader startup). Manual syncs always run regardless. Set to 0 to disable."),
        get_current = settings.get_cooldown,
        setting_key = "obsidian_sync_cooldown_seconds",
        min = settings.COOLDOWN_MIN,
        max = settings.COOLDOWN_MAX,
        step = settings.COOLDOWN_STEP,
        hold_step = settings.COOLDOWN_STEP * 2,
        default = settings.DEFAULT_COOLDOWN,
    })
end

local function set_resume_settle()
    local triggers = require("obsidian_sync_triggers")
    make_spin_setting({
        title = _("Wake settle delay (seconds)"),
        info = _("How long to wait after the device wakes before starting an auto-sync. Filters brief system wakes so they don't trigger unnecessary connection sequences. 0 disables the gate."),
        get_current = settings.get_resume_settle,
        setting_key = "obsidian_sync_resume_settle_seconds",
        min = settings.RESUME_SETTLE_MIN,
        max = settings.RESUME_SETTLE_MAX,
        step = settings.RESUME_SETTLE_STEP,
        hold_step = settings.RESUME_SETTLE_STEP * 2,
        default = settings.DEFAULT_RESUME_SETTLE,
        on_set = function(new_value)
            triggers.on_resume_settle_changed(new_value)
        end,
    })
end

local function set_battery_gate()
    make_spin_setting({
        title = _("Battery safety gate (%)"),
        info = _("Skip auto-syncing if battery capacity is below this percentage. Manual syncs always bypass this. Set to 0 to disable."),
        get_current = settings.get_battery_gate,
        setting_key = "obsidian_sync_battery_gate",
        min = settings.BATTERY_GATE_MIN,
        max = settings.BATTERY_GATE_MAX,
        step = settings.BATTERY_GATE_STEP,
        hold_step = settings.BATTERY_GATE_STEP * 2,
        default = settings.DEFAULT_BATTERY_GATE,
    })
end

local function set_max_file_size()
    make_spin_setting({
        title = _("Max file size limit (MB)"),
        info = _("Exclude files larger than this size in MB from syncing. Set to 0 to sync files of any size."),
        get_current = settings.get_max_file_size,
        setting_key = "obsidian_sync_max_file_size",
        min = settings.MAX_FILE_SIZE_MIN,
        max = settings.MAX_FILE_SIZE_MAX,
        step = settings.MAX_FILE_SIZE_STEP,
        hold_step = settings.MAX_FILE_SIZE_STEP * 2,
        default = settings.DEFAULT_MAX_FILE_SIZE,
    })
end

-- ---------- Sync history log viewer ----------

function show_sync_history()
    local history = settings.get_sync_history()
    if #history == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No sync history recorded yet."),
            timeout = 3,
        })
        return
    end

    local parts = {}
    -- Show in reverse order (most recent first)
    for i = #history, 1, -1 do
        local entry = history[i]
        local vault_name = "Unknown Vault"
        if entry.vault_id then
            local v, _ = settings.get_vault(entry.vault_id)
            if v then vault_name = v.name end
        end
        local time_str = os.date("%Y-%m-%d %H:%M:%S", entry.timestamp)
        local status_str = entry.cancelled and _("Cancelled") or (entry.failed > 0 and _("Failed") or _("Success"))
        
        table.insert(parts, string.format(
            "[%s] %s — %s\n" ..
            "  Downloaded: %d, Uploaded: %d, Unchanged: %d, Failed: %d",
            time_str, vault_name, status_str,
            entry.downloaded or 0, entry.uploaded or 0, entry.unchanged or 0, entry.failed or 0
        ))
    end

    UIManager:show(TextViewer:new{
        title = _("Obsidian Sync — History"),
        text = table.concat(parts, "\n-----------------------------\n\n"),
    })
end

-- ---------- Help text ----------

local HELP_TEXT = _([[
Obsidian Sync syncs your Obsidian vaults bidirectionally between your KOReader device and a WebDAV server.

CRITICAL FEATURE: EXCLUDING READING STATE FOLDERS (.sdr)
KOReader automatically generates a ".sdr" sidecar folder whenever you open a document. To prevent these metadata folders from cluttering your clean Obsidian notes, this plugin completely ignores all directories and files ending in ".sdr" during folder walks and server listings.

WHAT EACH MENU ITEM DOES

• Manage vaults
  View, edit, add, delete, or sync your Obsidian vaults. Each vault has its own credentials, directories, file filter, excluded folders, and sync direction.

• Excluded folders
  Comma-separated list of folders (e.g. .obsidian, .trash, templates) that will be completely ignored for that vault.

• Sync direction
  Options to Bidirectionally sync (Both), Download remote changes only, or Upload local changes only.

• Conflict strategy
  Options to resolve conflicts: Interactive (Prompt), Prefer Local (overwrite remote), Prefer Remote (overwrite local), or Keep Both (renames local and downloads remote).

• Auto sync triggers (submenu)
  - Enable auto sync — Master toggle for automatic runs.
  - Sync vault on startup — Run vault sync automatically when KOReader starts.
  - Sync vault on wake — Run vault sync automatically after the device wakes from sleep.
  - Auto sync cooldown — Minimum seconds between auto-triggered full vault syncs.
  - Wake settle delay — Wait window after wake before auto-sync runs.
]])

local function show_help()
    UIManager:show(TextViewer:new{
        title = _("Obsidian Sync — help"),
        text = HELP_TEXT,
    })
end

return {
    show_vault_list = show_vault_list,
    show_vault_editor = show_vault_editor,
    import_from_cloud_storage = import_from_cloud_storage,
    set_cooldown = set_cooldown,
    set_resume_settle = set_resume_settle,
    set_battery_gate = set_battery_gate,
    set_max_file_size = set_max_file_size,
    show_sync_history = show_sync_history,
    show_help = show_help,
}
