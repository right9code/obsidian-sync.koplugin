--[[--
Sync runner + presentation layer for Obsidian Sync.
--]]--

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialogTitle = require("ui/widget/buttondialogtitle")
local Event = require("ui/event")
local logger = require("logger")
local sync = require("obsidian_sync_sync")
local settings = require("obsidian_sync_settings")
local T = require("ffi/util").template
local _ = require("gettext")

-- ---------- per-runner stats ----------

local function init_stats_from_plan(plan_obj)
    return {
        downloaded = 0,
        uploaded = 0,
        unchanged = plan_obj.actions.skipped_unchanged,
        baselined = plan_obj.actions.baselined,
        conflicts_skipped = 0,
        failed = 0,
        failures = {},
        downloaded_rels = {},
    }
end

local function run_action_loop(plan_obj, stats, progressbar_dialog, on_action_failure)
    local downloads = plan_obj.actions.to_download
    local uploads = plan_obj.actions.to_upload
    local total_actions = #downloads + #uploads
    local current_idx = 0

    for i, a in ipairs(downloads) do
        if stats.cancel_sync then break end
        current_idx = current_idx + 1
        if progressbar_dialog then
            progressbar_dialog:reportProgress(current_idx)
        end

        local ok, msg = sync.do_action(plan_obj, "download", a)
        if ok then
            stats.downloaded = stats.downloaded + 1
            table.insert(stats.downloaded_rels, a.rel)
        else
            stats.failed = stats.failed + 1
            table.insert(stats.failures, a.rel .. " (" .. tostring(msg) .. ")")
            if on_action_failure then on_action_failure("download", a.rel, msg) end
        end
    end

    for i, a in ipairs(uploads) do
        if stats.cancel_sync then break end
        current_idx = current_idx + 1
        if progressbar_dialog then
            progressbar_dialog:reportProgress(current_idx)
        end

        local ok, msg = sync.do_action(plan_obj, "upload", a)
        if ok then
            stats.uploaded = stats.uploaded + 1
        else
            stats.failed = stats.failed + 1
            table.insert(stats.failures, a.rel .. " (" .. tostring(msg) .. ")")
            if on_action_failure then on_action_failure("upload", a.rel, msg) end
        end
    end

    if progressbar_dialog then
        if type(progressbar_dialog.close) == "function" then
            progressbar_dialog:close()
        else
            UIManager:close(progressbar_dialog)
        end
        UIManager:setDirty("all", "full")
    end
end

-- ---------- summary formatters ----------

local function show_summary(prefix, stats)
    local parts = {}
    table.insert(parts, T(_("%1 downloaded."), tostring(stats.downloaded)))
    table.insert(parts, T(_("%1 uploaded."), tostring(stats.uploaded)))
    if stats.unchanged > 0 then
        table.insert(parts, T(_("%1 unchanged."), tostring(stats.unchanged)))
    end
    if stats.baselined > 0 then
        table.insert(parts, T(_("%1 baselined."), tostring(stats.baselined)))
    end
    if stats.conflicts_skipped > 0 then
        table.insert(parts, T(_("%1 conflicts skipped."), tostring(stats.conflicts_skipped)))
    end
    if stats.failed > 0 then
        table.insert(parts, T(_("%1 failed."), tostring(stats.failed)))
    end
    local text = prefix .. " " .. table.concat(parts, " ")
    if stats.failed > 0 and #stats.failures > 0 then
        text = text .. "\n\n" .. table.concat(stats.failures, "\n")
    end
    UIManager:show(InfoMessage:new{ text = text })
end

-- ---------- library refresh ----------

local function notify_library_refresh(local_folder, downloaded_rels)
    if not downloaded_rels or #downloaded_rels == 0 then return end
    if type(local_folder) ~= "string" or local_folder == "" then return end
    local trimmed = local_folder:gsub("/+$", "")
    local seen = {}
    for i, rel in ipairs(downloaded_rels) do
        local book_path = trimmed .. "/" .. rel
        if book_path and not seen[book_path] then
            seen[book_path] = true
            UIManager:broadcastEvent(Event:new("InvalidateMetadataCache", book_path))
        end
    end
    local n = 0
    for k in pairs(seen) do n = n + 1 end
    logger.dbg(string.format("obsidian_sync: notify_library_refresh affected_books=%d total_rels=%d",
            n, #downloaded_rels))
    UIManager:broadcastEvent(Event:new("BookMetadataChanged"))
end

-- ---------- conflict resolution ----------

--- Rename the local file for "keep_both" strategy.
local function keep_both_rename(local_path)
    local base, ext = local_path:match("^(.+)(%.[^/%.]+)$")
    if not base then
        base = local_path
        ext = ""
    end
    local stamp = os.date("%Y%m%d_%H%M%S")
    local new_path = base .. "_conflict_" .. stamp .. ext
    local ok, err = os.rename(local_path, new_path)
    if ok then
        logger.dbg("obsidian_sync: keep_both renamed " .. local_path .. " -> " .. new_path)
        return true
    end
    logger.warn("obsidian_sync: keep_both rename failed: " .. tostring(err))
    return nil, err
end

--- Resolve conflicts automatically based on the strategy.
local function resolve_conflicts_auto(plan_obj, conflicts, stats, strategy, on_done)
    for i, c in ipairs(conflicts) do
        if strategy == "prefer_local" then
            logger.dbg("obsidian_sync: conflict auto-resolve rel=" .. c.rel .. " strategy=prefer_local")
            local ok, msg = sync.do_action(plan_obj, "upload", c)
            if ok then
                stats.uploaded = stats.uploaded + 1
            else
                stats.failed = stats.failed + 1
                table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
            end
        elseif strategy == "prefer_remote" then
            logger.dbg("obsidian_sync: conflict auto-resolve rel=" .. c.rel .. " strategy=prefer_remote")
            local ok, msg = sync.do_action(plan_obj, "download", c)
            if ok then
                stats.downloaded = stats.downloaded + 1
                table.insert(stats.downloaded_rels, c.rel)
            else
                stats.failed = stats.failed + 1
                table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
            end
        elseif strategy == "keep_both" then
            logger.dbg("obsidian_sync: conflict auto-resolve rel=" .. c.rel .. " strategy=keep_both")
            local rok, rerr = keep_both_rename(c.local_path)
            if rok then
                local ok, msg = sync.do_action(plan_obj, "download", c)
                if ok then
                    stats.downloaded = stats.downloaded + 1
                    table.insert(stats.downloaded_rels, c.rel)
                else
                    stats.failed = stats.failed + 1
                    table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
                end
            else
                stats.failed = stats.failed + 1
                table.insert(stats.failures, c.rel .. " (rename failed: " .. tostring(rerr) .. ")")
            end
        else
            -- skip unknown strategies
            stats.conflicts_skipped = stats.conflicts_skipped + 1
        end
    end
    on_done()
end

local function resolve_conflicts_interactive(plan_obj, conflicts, stats, on_done)
    local idx = 1
    local function next_one()
        if idx > #conflicts then on_done() return end
        local c = conflicts[idx]
        local dialog
        local function pick(action)
            UIManager:close(dialog)
            idx = idx + 1
            logger.dbg("obsidian_sync: conflict resolution rel=" .. c.rel .. " choice=" .. action)
            if action == "skip" then
                stats.conflicts_skipped = stats.conflicts_skipped + 1
                next_one()
                return
            end
            if action == "keep_both" then
                local rok, rerr = keep_both_rename(c.local_path)
                if rok then
                    local ok, msg = sync.do_action(plan_obj, "download", c)
                    if ok then
                        stats.downloaded = stats.downloaded + 1
                        table.insert(stats.downloaded_rels, c.rel)
                    else
                        stats.failed = stats.failed + 1
                        table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
                    end
                else
                    stats.failed = stats.failed + 1
                    table.insert(stats.failures, c.rel .. " (rename failed: " .. tostring(rerr) .. ")")
                end
                next_one()
                return
            end
            local ok, msg = sync.do_action(plan_obj, action, c)
            if ok then
                if action == "download" then
                    stats.downloaded = stats.downloaded + 1
                    if stats.downloaded_rels then
                        table.insert(stats.downloaded_rels, c.rel)
                    end
                else
                    stats.uploaded = stats.uploaded + 1
                end
            else
                stats.failed = stats.failed + 1
                table.insert(stats.failures, c.rel .. " (" .. tostring(msg) .. ")")
            end
            next_one()
        end
        dialog = ButtonDialogTitle:new{
            title = T(_("Conflict on %1\nBoth local and remote changed since last sync."), c.rel),
            buttons = {
                {{ text = _("Keep local (upload)"),     callback = function() pick("upload")    end }},
                {{ text = _("Keep remote (download)"),  callback = function() pick("download")  end }},
                {{ text = _("Keep both copies"),        callback = function() pick("keep_both") end }},
                {{ text = _("Skip"),                    callback = function() pick("skip")      end }},
            },
        }
        UIManager:show(dialog)
    end
    next_one()
end

-- ---------- wifi teardown helper ----------

local function turn_off_wifi_if_requested(ctx)
    if not ctx.turn_off_wifi then return end
    local NetworkMgr = require("ui/network/manager")
    if NetworkMgr.turnOffWifi then NetworkMgr:turnOffWifi() end
end

-- ---------- planned runner (unified) ----------

local function run_planned(plan_fn, ctx, opts)
    opts = opts or {}
    local silent_mode = opts.silent_mode == true
    local syncing_text = opts.syncing_text or _("Syncing…")
    local summary_prefix = opts.summary_prefix or _("Sync done.")
    local plan_failure_label = opts.plan_failure_label or _("sync")
    local plan_failure_prefix = opts.plan_failure_prefix or _("Sync failed: %1")
    local on_action_failure = opts.on_action_failure
    local on_done = opts.on_done

    local triggers = require("obsidian_sync_triggers")
    triggers.acquire_sync_lock()

    local syncing_msg
    if not silent_mode then
        syncing_msg = InfoMessage:new{ text = syncing_text }
        UIManager:show(syncing_msg)
        UIManager:forceRePaint()
    end

    local plan_obj, err = plan_fn(ctx)
    if not plan_obj then
        if syncing_msg then UIManager:close(syncing_msg) end
        logger.warn(string.format(
            "obsidian_sync: %s plan failed: %s", plan_failure_label, tostring(err)))
        UIManager:show(InfoMessage:new{
            text = T(plan_failure_prefix, tostring(err)),
        })
        turn_off_wifi_if_requested(ctx)
        triggers.release_sync_lock()
        if on_done then on_done() end
        return
    end

    if syncing_msg then UIManager:close(syncing_msg) end

    local stats = init_stats_from_plan(plan_obj)
    stats.cancel_sync = false

    local downloads = plan_obj.actions.to_download
    local uploads = plan_obj.actions.to_upload
    local total_actions = #downloads + #uploads

    local progressbar_dialog = nil
    if not silent_mode and total_actions > 0 then
        local ok, ProgressbarDialog = pcall(require, "ui/widget/progressbardialog")
        if ok and ProgressbarDialog then
            progressbar_dialog = ProgressbarDialog:new{
                title = syncing_text,
                subtitle = T(_("Preparing to transfer %1 files…"), tostring(total_actions)),
                progress_max = total_actions,
                refresh_time_seconds = 1,
                dismissable = true,
                dismiss_text = _("Cancel sync?"),
                dismiss_callback = function()
                    stats.cancel_sync = true
                end,
            }
            if progressbar_dialog.progress_bar then
                progressbar_dialog.progress_bar.fillcolor = require("ffi/blitbuffer").COLOR_BLACK
            end
            progressbar_dialog:show()
        end
    end

    run_action_loop(plan_obj, stats, progressbar_dialog, on_action_failure)

    if stats.cancel_sync then
        summary_prefix = _("Sync cancelled.")
    end

    local conflicts = stats.cancel_sync and {} or plan_obj.actions.conflicts
    local conflict_strategy = plan_obj.conflict_strategy or "interactive"
    local function finish()
        sync.save_cache(plan_obj)
        notify_library_refresh(plan_obj.local_folder, stats.downloaded_rels)
        if opts.log_done then opts.log_done(stats) end
        -- Log sync history
        settings.append_sync_history({
            timestamp = os.time(),
            vault_id = plan_obj.vault_id,
            downloaded = stats.downloaded,
            uploaded = stats.uploaded,
            unchanged = stats.unchanged,
            failed = stats.failed,
            cancelled = stats.cancel_sync or false,
        })
        if (not silent_mode) or stats.failed > 0 or stats.cancel_sync then
            show_summary(summary_prefix, stats)
        end
        turn_off_wifi_if_requested(ctx)
        triggers.release_sync_lock()
        if on_done then on_done() end
    end

    if #conflicts == 0 then
        finish()
        return
    end

    logger.info(string.format(
        "obsidian_sync: %s surfacing conflicts count=%d strategy=%s",
        plan_failure_label, #conflicts, conflict_strategy))

    if conflict_strategy == "interactive" then
        resolve_conflicts_interactive(plan_obj, conflicts, stats, finish)
    else
        resolve_conflicts_auto(plan_obj, conflicts, stats, conflict_strategy, finish)
    end
end

return {
    run_planned = run_planned,
    resolve_conflicts_interactive = resolve_conflicts_interactive,
    resolve_conflicts_auto = resolve_conflicts_auto,
    init_stats_from_plan = init_stats_from_plan,
    run_action_loop = run_action_loop,
    show_summary = show_summary,
    notify_library_refresh = notify_library_refresh,
    turn_off_wifi_if_requested = turn_off_wifi_if_requested,
}
