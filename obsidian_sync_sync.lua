--[[--
Sync logic for Obsidian Sync.
--]]--

local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local logger = require("logger")
local webdav = require("obsidian_sync_webdav")

local function load_lfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then return lfs end
    return require("lfs")
end

--- Count keys in a hash table.
local function count_keys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

--- Log plan summary.
local function log_plan_summary(name, remote_index, local_index, actions)
    logger.dbg(string.format(
        "obsidian_sync: %s done remote=%d local=%d download=%d upload=%d conflicts=%d baselined=%d unchanged=%d remote_gone=%d local_gone=%d",
        name,
        count_keys(remote_index), count_keys(local_index),
        #actions.to_download, #actions.to_upload, #actions.conflicts,
        actions.baselined, actions.skipped_unchanged,
        actions.skipped_remote_gone, actions.skipped_local_gone))
end

--- Parse extension filter string into lowercase set.
local function parse_extensions(str)
    if not str or str:match("^%s*$") then
        return nil
    end
    local set = {}
    for raw_ext in str:gmatch("[^,%s]+") do
        local ext = raw_ext:lower():gsub("^%.", "")
        if ext ~= "" then
            set[ext] = true
        end
    end
    if next(set) == nil then
        return nil
    end
    return set
end

--- Parse comma-separated list of folders into a lowercase set.
local function parse_exclusions(str)
    if not str or str:match("^%s*$") then
        return nil
    end
    local set = {}
    for raw_dir in str:gmatch("[^,%s]+") do
        local dir = raw_dir:lower():gsub("^/+", ""):gsub("/+$", "")
        if dir ~= "" then
            set[dir] = true
        end
    end
    if next(set) == nil then
        return nil
    end
    return set
end

--- Check if a relative path has segments matching any excluded folder.
local function is_excluded_path(rel, exclusions_set)
    if not exclusions_set then return false end
    for segment in rel:gmatch("[^/]+") do
        local seg_lower = segment:lower()
        if exclusions_set[seg_lower] then
            return true
        end
    end
    return false
end

--- Check if path has an extension in the allowed set.
local function extension_allowed(path, extensions_set)
    -- If the user did not specify any extensions filter, we sync EVERYTHING in Obsidian vaults!
    if not extensions_set then
        return true
    end
    local ext = path:match("%.([^/.]+)$")
    if not ext then return false end
    ext = ext:lower()
    return extensions_set[ext] == true
end

--- Reject relpaths that would escape the sync root or contain a NUL byte.
local function rel_is_safe(rel)
    if not rel or rel == "" then return false end
    if rel:find("\0", 1, true) then return false end
    if rel:sub(1, 1) == "/" then return false end
    for segment in rel:gmatch("[^/]+") do
        if segment == ".." or segment == "." then return false end
    end
    return true
end

--- Get base path from WebDAV URL (path part only, no trailing slash).
local function base_path_from_url(url)
    url = webdav.normalize_url(url)
    local path = url:match("^https?://[^/]+(.+)$") or ""
    path = path:gsub("^/+", ""):gsub("/+$", "")
    return path
end

--- Strip the server's base path prefix from a remote resource path.
local function rel_from_remote_path(path, base)
    local rel = (path or ""):gsub("^/+", "")
    if base ~= "" and rel:sub(1, #base) == base then
        rel = rel:sub(#base + 1):gsub("^/+", "")
    end
    return rel
end

--- Identifies sidecar payload files or directories that live under `*.sdr/`.
local function is_sidecar_path(rel)
    for segment in rel:gmatch("[^/]+") do
        if segment:match("%.sdr$") then return true end
    end
    return false
end

--- Recursively collect local files under `folder`.
local function walk_local(folder, predicate, exclusions_set, max_file_size_bytes)
    local lfs = load_lfs()
    local out = {}
    local function recurse(dir, prefix)
        local dir_attr = lfs.attributes(dir)
        if not dir_attr or dir_attr.mode ~= "directory" then return end
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok or not iter then
            logger.warn("obsidian_sync: walk_local skip dir=" .. tostring(dir)
                .. " err=" .. tostring(iter or "no iterator"))
            return
        end
        for entry in iter, state do
            if entry ~= "." and entry ~= ".." then
                local full = dir .. "/" .. entry
                local attr = lfs.attributes(full)
                if attr then
                    local rel = prefix == "" and entry or (prefix .. "/" .. entry)
                    if attr.mode == "directory" then
                        -- CRITICAL EXCLUSION: Skip recursing into any KOReader reading state folders (.sdr)
                        local is_sdr = entry:match("%.sdr$")
                        local is_excluded = is_excluded_path(rel, exclusions_set)
                        if not is_sdr and not is_excluded then
                            recurse(full, rel)
                        end
                    elseif attr.mode == "file" and rel_is_safe(rel) and predicate(entry, rel) then
                        local is_excluded = is_excluded_path(rel, exclusions_set)
                        local too_large = max_file_size_bytes and max_file_size_bytes > 0 and attr.size > max_file_size_bytes
                        if not is_excluded and not too_large then
                            out[rel] = {
                                path = full,
                                mtime = attr.modification,
                                size = attr.size,
                            }
                        end
                    end
                end
            end
        end
    end
    recurse(folder:gsub("/+$", ""), "")
    return out
end

--- Honours the extension and size filters so we only consider files we want to sync.
local function walk_local_files(folder, extensions_set, exclusions_set, max_file_size_bytes)
    return walk_local(folder, function(_, rel)
        return extension_allowed(rel, extensions_set)
    end, exclusions_set, max_file_size_bytes)
end

local function open_cache()
    local path = DataStorage:getSettingsDir() .. "/obsidian_sync_state.lua"
    return LuaSettings:open(path)
end

local function load_cache_files(cache, vault_id)
    local key = vault_id and ("vault_" .. vault_id .. "_files") or "files"
    local files = cache:readSetting(key)
    if type(files) ~= "table" then files = {} end
    return files
end

--- True when remote-side fingerprints differ from cache entry.
local function remote_changed(remote, cached)
    if not cached then return true end
    if remote.etag and cached.remote_etag and remote.etag ~= cached.remote_etag then
        return true
    end
    if remote.mtime and cached.remote_mtime and remote.mtime ~= cached.remote_mtime then
        return true
    end
    if not remote.etag and not remote.mtime then return false end
    if (remote.etag and cached.remote_etag and remote.etag == cached.remote_etag)
            or (remote.mtime and cached.remote_mtime and remote.mtime == cached.remote_mtime) then
        return false
    end
    return true
end

--- True when local-side fingerprints differ from cache entry.
local function local_changed(loc, cached)
    if not cached then return true end
    if loc.size ~= cached.local_size then return true end
    if math.abs((loc.mtime or 0) - (cached.local_mtime or 0)) >= 2 then return true end
    return false
end

local function build_remote_url(server_url, rel)
    local base = webdav.normalize_url(server_url):gsub("/+$", "")
    local path = rel:gsub("^/+", "")
    return base .. "/" .. path
end

local function update_cache_entry(cache_files, rel, remote, loc, etag_override)
    cache_files[rel] = {
        remote_etag = (etag_override ~= nil) and etag_override or (remote and remote.etag),
        remote_mtime = remote and remote.mtime or nil,
        local_mtime = loc and loc.mtime or nil,
        local_size = loc and loc.size or nil,
    }
end

local function stat_local(path)
    local lfs = load_lfs()
    local attr = lfs.attributes(path)
    if not attr or attr.mode ~= "file" then return nil end
    return { path = path, mtime = attr.modification, size = attr.size }
end

--- Diff remote, local, and cache indices into action lists.
local function diff_indices(remote_index, local_index, cache_files, server_url, local_folder)
    local actions = {
        to_download = {},
        to_upload = {},
        conflicts = {},
        skipped_unchanged = 0,
        skipped_remote_gone = 0,
        skipped_local_gone = 0,
        baselined = 0,
    }

    local seen = {}
    for rel in pairs(remote_index) do seen[rel] = true end
    for rel in pairs(local_index) do seen[rel] = true end
    for rel in pairs(cache_files) do seen[rel] = true end

    local cache_dirty = false

    for rel in pairs(seen) do
        local r = remote_index[rel]
        local l = local_index[rel]
        local c = cache_files[rel]
        local local_path = local_folder .. "/" .. rel

        if r and not l then
            if c then
                actions.skipped_local_gone = actions.skipped_local_gone + 1
            else
                table.insert(actions.to_download, {
                    rel = rel,
                    remote_url = r.href,
                    local_path = local_path,
                    remote = r,
                })
            end
        elseif l and not r then
            if c then
                actions.skipped_remote_gone = actions.skipped_remote_gone + 1
            else
                local remote_url = build_remote_url(server_url, rel)
                table.insert(actions.to_upload, {
                    rel = rel,
                    remote_url = remote_url,
                    local_path = l.path,
                    ["local"] = l,
                })
            end
        elseif r and l then
            if not c then
                update_cache_entry(cache_files, rel, r, l)
                cache_dirty = true
                actions.baselined = actions.baselined + 1
            else
                local rc = remote_changed(r, c)
                local lc = local_changed(l, c)
                if lc then
                    logger.dbg(string.format(
                        "obsidian_sync: local-changed rel=%s mtime cached=%s now=%s size cached=%s now=%s",
                        rel,
                        tostring(c.local_mtime), tostring(l.mtime),
                        tostring(c.local_size), tostring(l.size)))
                end
                if rc and lc then
                    logger.dbg("obsidian_sync: diff rel=" .. rel .. " decision=conflict")
                    table.insert(actions.conflicts, {
                        rel = rel,
                        remote_url = r.href,
                        local_path = local_path,
                        remote = r,
                        ["local"] = l,
                    })
                elseif rc then
                    logger.dbg("obsidian_sync: diff rel=" .. rel .. " decision=download reason=remote-changed")
                    table.insert(actions.to_download, {
                        rel = rel,
                        remote_url = r.href,
                        local_path = local_path,
                        remote = r,
                    })
                elseif lc then
                    logger.dbg("obsidian_sync: diff rel=" .. rel .. " decision=upload reason=local-changed")
                    local remote_url = build_remote_url(server_url, rel)
                    table.insert(actions.to_upload, {
                        rel = rel,
                        remote_url = remote_url,
                        local_path = l.path,
                        ["local"] = l,
                    })
                else
                    actions.skipped_unchanged = actions.skipped_unchanged + 1
                end
            end
        end
    end

    return actions, cache_dirty
end

--- Build a remote-resource index.
local function build_remote_index(list, server_url, keep, exclusions_set)
    local base = base_path_from_url(server_url)
    local origin = webdav.normalize_url(server_url):match("^(https?://[^/]+)")
    local index = {}
    for _, e in ipairs(list) do
        if not e.is_collection then
            local rel = rel_from_remote_path(e.path or "", base)
            if rel ~= "" then
                local is_excluded = is_excluded_path(rel, exclusions_set)
                if not rel_is_safe(rel) then
                    logger.dbg("obsidian_sync: drop unsafe remote rel=" .. rel)
                elseif is_sidecar_path(rel) or is_excluded then
                    -- CRITICAL EXCLUSION: Ignore sidecar/excluded folder on remote WebDAV
                    logger.dbg("obsidian_sync: ignore sidecar or excluded remote rel=" .. rel)
                elseif keep(rel, e) then
                    local href_full = e.href_full or e.href
                    if not href_full:match("^https?://") then
                        href_full = origin .. (href_full:gsub("^/+", "/"))
                    end
                    index[rel] = {
                        href = href_full,
                        etag = e.etag,
                        mtime = e.mtime,
                    }
                end
            end
        end
    end
    return index
end

local function validate_two_way_inputs(server_url, local_folder)
    if not server_url or server_url == "" then
        return nil, "Server URL is not set"
    end
    if not webdav.url_has_host(server_url) then
        return nil, "Server URL has no host (e.g. use https://example.com/webdav)"
    end
    if not local_folder or local_folder == "" then
        return nil, "Vault folder is not set"
    end
    return local_folder:gsub("/+$", "")
end

--- Plan a two-way sync of Obsidian files.
local function plan(server_url, username, password, local_folder, extensions_filter, excluded_folders, sync_direction, vault_id, max_file_size_mb, conflict_strategy)
    local trimmed_folder, verr = validate_two_way_inputs(server_url, local_folder)
    if not trimmed_folder then return nil, verr end
    local_folder = trimmed_folder
    sync_direction = sync_direction or "both"
    conflict_strategy = conflict_strategy or "interactive"
    local max_file_size_bytes = (max_file_size_mb and max_file_size_mb > 0) and (max_file_size_mb * 1024 * 1024) or nil

    local list, code, err = webdav.list_all(server_url, username, password)
    if not list then
        return nil, "List failed: " .. tostring(code) .. " " .. tostring(err)
    end

    local extensions_set = parse_extensions(extensions_filter)
    local exclusions_set = parse_exclusions(excluded_folders)

    local remote_index = build_remote_index(list, server_url, function(rel, e)
        return extension_allowed(rel, extensions_set)
    end, exclusions_set)

    local local_index = walk_local_files(local_folder, extensions_set, exclusions_set, max_file_size_bytes)

    local cache = open_cache()
    local cache_files = load_cache_files(cache, vault_id)

    local actions, cache_dirty = diff_indices(remote_index, local_index, cache_files,
            server_url, local_folder)

    -- Handle sync direction filtering
    if sync_direction == "download" then
        actions.to_upload = {}
    elseif sync_direction == "upload" then
        actions.to_download = {}
    end

    log_plan_summary("plan", remote_index, local_index, actions)

    local cache_key = vault_id and ("vault_" .. vault_id .. "_files") or "files"
    if cache_dirty then
        cache:saveSetting(cache_key, cache_files)
        cache:flush()
    end

    return {
        vault_id = vault_id,
        server_url = server_url,
        username = username,
        password = password,
        local_folder = local_folder,
        cache = cache,
        cache_files = cache_files,
        actions = actions,
        conflict_strategy = conflict_strategy,
    }
end

--- Execute one planned action.
local function do_action(p, kind, action)
    if kind == "download" then
        logger.dbg("obsidian_sync: action=download rel=" .. action.rel)
        local ok, msg = webdav.download_file(action.remote_url, action.local_path, p.username, p.password)
        if not ok then
            logger.dbg("obsidian_sync: action=download rel=" .. action.rel .. " result=fail msg=" .. tostring(msg))
            return nil, msg
        end
        local loc = stat_local(action.local_path)
        update_cache_entry(p.cache_files, action.rel, action.remote, loc)
        logger.dbg("obsidian_sync: action=download rel=" .. action.rel .. " result=ok size=" .. tostring(loc and loc.size))
        return true
    elseif kind == "upload" then
        logger.dbg("obsidian_sync: action=upload rel=" .. action.rel)
        local _, derr = webdav.ensure_remote_dirs(p.server_url, action.rel, p.username, p.password)
        if derr then
            logger.dbg("obsidian_sync: action=upload rel=" .. action.rel .. " result=fail-mkcol msg=" .. tostring(derr))
            return nil, derr
        end
        local ok, etag_from_put = webdav.upload_file(action.remote_url, action.local_path, p.username, p.password)
        if not ok then
            logger.dbg("obsidian_sync: action=upload rel=" .. action.rel .. " result=fail-put msg=" .. tostring(etag_from_put))
            return nil, etag_from_put
        end
        local props = webdav.get_props(action.remote_url, p.username, p.password)
        local remote_after = {
            etag = (props and props.etag) or etag_from_put,
            mtime = props and props.mtime,
        }
        local loc = stat_local(action.local_path) or action["local"]
        update_cache_entry(p.cache_files, action.rel, remote_after, loc)
        logger.dbg("obsidian_sync: action=upload rel=" .. action.rel .. " result=ok size=" .. tostring(loc and loc.size) .. " etag=" .. tostring(remote_after.etag))
        return true
    end
    return nil, "unknown action"
end

local function save_cache(p)
    if not p or not p.cache then return end
    local cache_key = p.vault_id and ("vault_" .. p.vault_id .. "_files") or "files"
    p.cache:saveSetting(cache_key, p.cache_files)
    p.cache:flush()
    logger.dbg("obsidian_sync: cache flushed rows=" .. tostring(count_keys(p.cache_files)))
end

return {
    plan = plan,
    do_action = do_action,
    save_cache = save_cache,
}
