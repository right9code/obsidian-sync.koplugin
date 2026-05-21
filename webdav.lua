--[[--
WebDAV client for KOReader plugin.
Uses PROPFIND to list files and GET to download.
--]]--

local ltn12 = require("ltn12")
local http = require("socket.http")
local logger = require("logger")
local util = require("util")
-- Use KOReader's socketutil for timeouts (same as WebDavApi)
local socketutil
local ok_su = pcall(function() socketutil = require("socketutil") end)
if not ok_su or not socketutil then socketutil = false end

--- URL encode a string (encode spaces and special characters)
local function url_encode(str)
    if not str then return "" end
    str = str:gsub("([^%w%-%.%_%~%/:])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return str
end

local function normalize_url(url)
    if not url or type(url) ~= "string" then return "" end
    url = url:gsub("^%s+", ""):gsub("%s+$", ""):gsub("/*$", "")
    if url == "" then return "" end
    if not url:match("^https?://") then
        url = "https://" .. url
    end
    return url
end

--- Return true if URL has a non-empty host (e.g. https://host/path -> true).
local function url_has_host(url)
    local u = normalize_url(url)
    if u == "" then return false end
    local host = u:match("^https?://([^/%s]+)")
    return host and host ~= ""
end

--- PROPFIND body.
local PROPFIND_BODY = '<?xml version="1.0"?>' ..
    '<a:propfind xmlns:a="DAV:">' ..
        '<a:prop>' ..
            '<a:resourcetype/>' ..
            '<a:getcontentlength/>' ..
            '<a:getetag/>' ..
            '<a:getlastmodified/>' ..
        '</a:prop>' ..
    '</a:propfind>'

local MONTHS = {
    Jan=1, Feb=2, Mar=3, Apr=4, May=5, Jun=6,
    Jul=7, Aug=8, Sep=9, Oct=10, Nov=11, Dec=12,
}

--- Local-vs-UTC offset in seconds (positive west of GMT, e.g. +18000 in EST).
local function compute_tz_offset()
    local now = os.time()
    local utc_table = os.date("!*t", now)
    if type(utc_table) ~= "table" then return 0 end
    utc_table.isdst = false
    local local_interpretation = os.time(utc_table)
    if type(local_interpretation) ~= "number" then return 0 end
    return math.floor(os.difftime(local_interpretation, now))
end
local TZ_OFFSET = compute_tz_offset()

--- Parse RFC 1123 HTTP-date to UTC epoch seconds.
local function parse_http_date(s)
    if not s or type(s) ~= "string" then return nil end
    local day, mon, year, hour, minute, sec = s:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)")
    if not day then return nil end
    local m = MONTHS[mon]
    if not m then return nil end
    local ok, t = pcall(os.time, {
        year = tonumber(year), month = m, day = tonumber(day),
        hour = tonumber(hour), min = tonumber(minute), sec = tonumber(sec),
        isdst = false,
    })
    if ok and type(t) == "number" then return t - TZ_OFFSET end
    return nil
end

--- Decode XML entities in a string.
local function decode_xml_entities(s)
    if not s then return "" end
    s = s:gsub("&amp;", "&")
    s = s:gsub("&lt;", "<")
    s = s:gsub("&gt;", ">")
    s = s:gsub("&quot;", "\"")
    s = s:gsub("&apos;", "'")
    return s
end

--- Parse PROPFIND XML response.
local function parse_propfind_response(body)
    local list = {}
    for block in (body or ""):gmatch("<[^:]*:response[^>]*>.-</[^:]*:response>") do
        local href_raw = block:match("<[^:]*:href[^>]*>([^<]+)</[^:]*:href>")
        if href_raw then
            href_raw = decode_xml_entities(href_raw)
            local href = href_raw:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
            local is_collection = not not block:match("<[^:]*:collection[^/]*/>")
            local path = href
            if path:match("^https?://") then
                path = path:gsub("^https?://[^/]+", "")
            end
            path = path:gsub("^/+", ""):gsub("/+$", "")
            if path == "" then path = "/" end
            local etag = block:match("<[^:]*:getetag[^>]*>([^<]+)</[^:]*:getetag>")
            if etag then
                etag = etag:gsub('^%s*"', ''):gsub('"%s*$', '')
            end
            local lastmod = block:match("<[^:]*:getlastmodified[^>]*>([^<]+)</[^:]*:getlastmodified>")
            local mtime = parse_http_date(lastmod)
            table.insert(list, {
                href = href,
                href_raw = href_raw,
                is_collection = is_collection,
                path = path,
                etag = etag,
                mtime = mtime,
            })
        end
    end
    return list
end

local function do_request(label, request, timeout_pair)
    if socketutil and socketutil.set_timeout then
        if timeout_pair then
            socketutil:set_timeout(timeout_pair[1], timeout_pair[2])
        else
            socketutil:set_timeout()
        end
    end
    local _, code, headers, status = http.request(request)
    if socketutil and socketutil.reset_timeout then
        socketutil:reset_timeout()
    end
    logger.dbg(string.format(
        "obsidian_sync: %s url=%s status=%s",
        label, request.url, tostring(code)))
    return code, headers, status
end

--- List a WebDAV URL (single level).
local function list_one(url, username, password, depth)
    url = normalize_url(url)
    if not url_has_host(url) then
        return nil, nil, "host or service not provided, or not known"
    end
    if url:sub(-1) ~= "/" then url = url .. "/" end
    depth = depth or "1"
    local body = {}
    local code, _, status = do_request(
        "PROPFIND", {
            url = url,
            method = "PROPFIND",
            headers = {
                ["Content-Type"] = "application/xml",
                ["Depth"] = depth,
                ["Content-Length"] = #PROPFIND_BODY,
            },
            source = ltn12.source.string(PROPFIND_BODY),
            sink = ltn12.sink.table(body),
            user = (username and username ~= "") and username or nil,
            password = (password and password ~= "") and password or nil,
        })
    local body_str = table.concat(body)
    if type(code) ~= "number" or code < 200 or code > 299 then
        local err_msg = body_str or tostring(status) or ""
        if #err_msg > 200 then err_msg = err_msg:sub(1, 200) .. "…" end
        return nil, code or status, err_msg
    end
    local list = parse_propfind_response(body_str)
    logger.dbg("obsidian_sync: PROPFIND url=" .. url .. " entries=" .. tostring(#list))
    return list, code
end

--- Fetch a single resource's WebDAV properties.
local function get_props(url, username, password)
    url = normalize_url(url)
    if not url_has_host(url) then
        return nil, "host or service not provided, or not known"
    end
    url = url_encode(url)
    local body = {}
    local code = do_request(
        "PROPFIND depth=0", {
            url = url,
            method = "PROPFIND",
            headers = {
                ["Content-Type"] = "application/xml",
                ["Depth"] = "0",
                ["Content-Length"] = #PROPFIND_BODY,
            },
            source = ltn12.source.string(PROPFIND_BODY),
            sink = ltn12.sink.table(body),
            user = (username and username ~= "") and username or nil,
            password = (password and password ~= "") and password or nil,
        })
    if type(code) ~= "number" or code < 200 or code > 299 then
        return nil, code
    end
    local list = parse_propfind_response(table.concat(body))
    logger.dbg("obsidian_sync: PROPFIND depth=0 url=" .. url .. " entries=" .. tostring(#list))
    return list[1]
end

local infinity_unsupported = {}

--- Collect all file URLs under base_url recursively.
local function list_all(base_url, username, password)
    base_url = normalize_url(base_url)
    local base_domain = base_url:match("^(https?://[^/]+)") or ""

    if base_domain ~= "" and not infinity_unsupported[base_domain] then
        local list, code, err = list_one(base_url, username, password, "infinity")
        if list then
            local req_path = base_url:gsub("^https?://[^/]+", ""):gsub("^/+", ""):gsub("/+$", "")
            req_path = req_path:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
            local all = {}
            for _, e in ipairs(list) do
                local href_full = e.href
                if not href_full:match("^https?://") then
                    href_full = base_domain .. (href_full:gsub("^/+", "/"))
                end
                local e_path_norm = (e.path or ""):gsub("^/+", ""):gsub("/+$", "")
                if e_path_norm ~= req_path and e_path_norm ~= "" then
                    e.href_full = href_full
                    table.insert(all, e)
                end
            end
            logger.dbg("obsidian_sync: list_all depth=infinity entries=" .. tostring(#all))
            return all
        end
        if type(code) == "number" and ((code >= 400 and code < 500) or code == 501) then
            logger.info("obsidian_sync: list_all depth=infinity refused status=" .. tostring(code)
                .. " host=" .. base_domain .. " — falling back to recursive Depth: 1")
            infinity_unsupported[base_domain] = true
        elseif type(code) == "number" and code >= 500 and code < 600 then
            logger.info("obsidian_sync: list_all depth=infinity transient status=" .. tostring(code)
                .. " host=" .. base_domain .. " — trying recursive (will retry fast path next sync)")
        else
            logger.dbg("obsidian_sync: list_all depth=infinity error code=" .. tostring(code)
                .. " err=" .. tostring(err) .. " — trying recursive")
        end
    end

    local all = {}
    local function recurse(url)
        local list, code, err = list_one(url, username, password, "1")
        if not list then
            return nil, code, err
        end
        local url_path = url:gsub("^https?://[^/]+", ""):gsub("^/+", ""):gsub("/+$", "")
        url_path = url_path:gsub("%%(%x%x)", function(x) return string.char(tonumber(x, 16)) end)
        for _, e in ipairs(list) do
            local href_full = e.href
            if not href_full:match("^https?://") and base_domain ~= "" then
                href_full = base_domain .. (href_full:gsub("^/+", "/"))
            end
            local href_request = e.href_raw or e.href
            if not href_request:match("^https?://") and base_domain ~= "" then
                href_request = base_domain .. (href_request:gsub("^/+", "/"))
            end
            local e_path_norm = (e.path or ""):gsub("^/+", ""):gsub("/+$", "")
            if e_path_norm ~= url_path and e_path_norm ~= "" then
                e.href_full = href_full
                table.insert(all, e)
                if e.is_collection then
                    local ok, c, m = recurse(href_request)
                    if not ok then return nil, c, m end
                end
            end
        end
        return true
    end
    local ok, c, m = recurse(base_url)
    if not ok then return nil, c, m end
    return all
end

--- Download one file.
local function download_file(remote_url, local_path, username, password)
    local url = url_encode(normalize_url(remote_url))
    local dir = local_path:match("^(.+)/[^/]+$")
    if dir then
        local ok_mp, mp_err = util.makePath(dir)
        if not ok_mp then return nil, mp_err end
    end
    local f, ferr = io.open(local_path, "wb")
    if not f then return nil, ferr end
    local code = do_request("GET", {
        url = url,
        method = "GET",
        sink = ltn12.sink.file(f),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    }, socketutil and { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT } or nil)
    if type(code) ~= "number" or code ~= 200 then
        os.remove(local_path)
        return nil, "HTTP " .. tostring(code)
    end
    return true
end

--- Create a WebDAV collection.
local function mkcol(remote_url, username, password)
    local url = url_encode(normalize_url(remote_url))
    if url:sub(-1) ~= "/" then url = url .. "/" end
    local body = {}
    local code = do_request("MKCOL", {
        url = url,
        method = "MKCOL",
        sink = ltn12.sink.table(body),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    })
    if type(code) == "number" and ((code >= 200 and code < 300) or code == 405) then
        return true
    end
    return nil, "HTTP " .. tostring(code)
end

--- Ensure every parent collection of `rel_path` exists.
local function ensure_remote_dirs(server_url, rel_path, username, password)
    if not rel_path or rel_path == "" then return true end
    local parts = {}
    for segment in rel_path:gmatch("[^/]+") do
        table.insert(parts, segment)
    end
    if #parts < 2 then return true end
    local base = normalize_url(server_url):gsub("/+$", "")
    local accum = base
    for i = 1, #parts - 1 do
        accum = accum .. "/" .. parts[i]
        local ok, err = mkcol(accum, username, password)
        if not ok then return nil, err end
    end
    return true
end

--- Upload a local file via PUT.
local function upload_file(remote_url, local_path, username, password)
    local f, ferr = io.open(local_path, "rb")
    if not f then return nil, ferr end
    local size = f:seek("end") or 0
    f:seek("set", 0)

    local url = url_encode(normalize_url(remote_url))
    local response_body = {}
    logger.dbg("obsidian_sync: PUT prepare url=" .. url .. " size=" .. tostring(size))
    local code, headers = do_request("PUT", {
        url = url,
        method = "PUT",
        headers = {
            ["Content-Length"] = tostring(size),
            ["Content-Type"] = "application/octet-stream",
        },
        source = ltn12.source.file(f),
        sink = ltn12.sink.table(response_body),
        user = (username and username ~= "") and username or nil,
        password = (password and password ~= "") and password or nil,
    }, socketutil and { socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT } or nil)
    if type(code) ~= "number" or code < 200 or code > 299 then
        return nil, "HTTP " .. tostring(code)
    end
    local etag = headers and (headers.etag or headers.ETag)
    if etag then etag = etag:gsub('^%s*"', ''):gsub('"%s*$', '') end
    return true, etag
end

return {
    normalize_url = normalize_url,
    url_has_host = url_has_host,
    url_encode = url_encode,
    list_one = list_one,
    list_all = list_all,
    download_file = download_file,
    upload_file = upload_file,
    mkcol = mkcol,
    ensure_remote_dirs = ensure_remote_dirs,
    get_props = get_props,
    parse_http_date = parse_http_date,
}
