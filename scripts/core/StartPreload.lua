-- 定向资源预热：不是世界初始化、Lua线程池或开始门禁。
-- 只排队到下一Update：先DownloadResources，再每帧最多提交一个后台资源。
-- queued/下载完成/后台入队都不等于ready；成功事件只证明资源阶段，不证明GPU/NanoVG就绪。
-- 缓存指针可能是DWP占位，单列cached，不读不存在的loaded属性、不无限等事件。
local M = {}
local MAX_ITEMS, TIMEOUT_MS = 8, 15000

-- NavigationHUD真实首屏映射；不require UI/HUD/map/GameState，不加载肖像/LOD/完整底图。
local HUD_ICONS = {
    "image/icon_pol_编户齐民.png", "image/icon_tech_度量衡.png",
    "image/icon_tech_井田农耕.png", "image/icon_war_双剑交叉.png",
    "image/icon_era_春秋礼乐.png",
}

local function path(value)
    if type(value) ~= "string" then return "" end
    return (value:gsub("\\", "/"):gsub("^%./", ""))
end
local function atom(value)
    local text = tostring(value or "")
    return tostring(#text) .. ":" .. text
end

-- 只描述配置，不是资源内容hash；MapPack没有version API，不捏造版本号。
local function snapshotFromProject()
    local pack = require("data.MapPack")
    local mods = require("mods.ModManager")
    local active = pack.getActive()
    local snapshot = {
        packId = pack.activeId or active.id, mapW = pack.MAP_W, mapH = pack.MAP_H,
        bitmapW = pack.BITMAP_W, bitmapH = pack.BITMAP_H,
        provinceIdPath = pack.PROVINCE_ID_PATH, terrainShadePath = pack.TERRAIN_SHADE_PATH,
        mods = {},
    }
    for _, mod in ipairs(mods.listMods()) do
        if mods.isEnabled(mod.id) then
            snapshot.mods[#snapshot.mods + 1] = { id = mod.id, version = mod.version }
        end
    end
    return snapshot
end

local function config(snapshot)
    local mods = {}
    for _, mod in ipairs(snapshot.mods or {}) do
        mods[#mods + 1] = { id = tostring(mod.id or ""), version = tostring(mod.version or "") }
    end
    table.sort(mods, function(a, b)
        if a.id ~= b.id then return a.id < b.id end
        return a.version < b.version
    end)
    local parts = { "config-v1", atom(snapshot.packId), atom(snapshot.mapW), atom(snapshot.mapH),
        atom(snapshot.bitmapW), atom(snapshot.bitmapH), atom(path(snapshot.provinceIdPath)),
        atom(path(snapshot.terrainShadePath)) }
    for _, mod in ipairs(mods) do parts[#parts + 1] = atom(mod.id) .. atom(mod.version) end
    return table.concat(parts, "|")
end

local function defaultList(snapshot)
    local out = {}
    if path(snapshot.provinceIdPath) ~= "" then
        out[#out + 1] = { type = "Image", name = snapshot.provinceIdPath, optional = false }
    end
    if path(snapshot.terrainShadePath) ~= "" then
        out[#out + 1] = { type = "Texture2D", name = snapshot.terrainShadePath, optional = true }
    end
    for _, name in ipairs(HUD_ICONS) do out[#out + 1] = { type = "Texture2D", name = name, optional = true } end
    return out
end

local function entries(list)
    ---@type table<string, table>
    local byName = {}
    local out = {}
    for _, item in ipairs(list) do
        local name = path(item.name)
        assert(name ~= "", "预热资源路径为空")
        assert(item.type == "Image" or item.type == "Texture2D", "预热只接受Image/Texture2D")
        local previous = byName[name]
        if previous then
            assert(previous.type == item.type, "完成事件不带type，清单禁止同路径多type：" .. name)
        else
            assert(#out < MAX_ITEMS, "预热清单超出首屏小清单上限")
            local entry = { type = item.type, name = name, optional = item.optional == true, state = "queued" }
            out[#out + 1], byName[name] = entry, entry
        end
    end
    return out, byName
end

local function runtimeDefaults()
    return {
        cache = cache,
        clock = function() return time:GetElapsedTime() * 1000 end,
        frame = function() return time:GetFrameNumber() end,
        snapshot = snapshotFromProject,
        createScope = function()
            local node = Node()
            return node, node:CreateScriptObject("LuaScriptObject")
        end,
        log = print,
    }
end

--- 独立控制器供无网络fake专项；正常业务使用模块start/stop/getStatus单例。
--- runtime注入cache/createScope/clock/frame/snapshot/log，不替换全局引擎和其他模块。
---@param runtime table
---@return table
function M.create(runtime)
    local api = {}
    ---@type table|nil
    local current = nil
    ---@type table|nil
    local last = nil
    local generation = 0

    local function alive(j) return current == j and j.active end
    local function cleanup(j)
        j.active = false -- 先撤资格，Unsubscribe/Dispose触发的迟到回调也只能早退。
        if j.scope then pcall(function() j.scope:UnsubscribeFromAllEvents() end) end
        if j.node then pcall(function() j.node:Dispose() end) end
        j.scope, j.node = nil, nil
        if current == j then current = nil end
        last = j
    end
    local function finish(j, state, reason)
        if not alive(j) then return end
        j.status, j.reason, j.elapsedMs = state, reason, math.max(0, runtime.clock() - j.startedAt)
        cleanup(j)
        runtime.log(string.format("[StartPreload:v1] %s session=%d total=%d wall=%.1fms%s；非GPU/NanoVG就绪，不挡开始",
            state, j.generation, #j.items, j.elapsedMs, reason and (" reason=" .. reason) or ""))
    end
    local function settle(j)
        local ready, cached, failed = 0, 0, 0
        for _, item in ipairs(j.items) do
            if item.state == "ready" then ready = ready + 1
            elseif item.state == "cached" then cached = cached + 1
            elseif item.state == "failed" then failed = failed + 1
            else return end
        end
        if failed > 0 then finish(j, ready + cached > 0 and "partial" or "failed", "部分资源预热失败")
        elseif cached > 0 then finish(j, "cached", "已有缓存指针，可能是DWP占位，不声称内容ready")
        else finish(j, "ready", "仅后台资源成功事件；不含GPU/NanoVG") end
    end
    local function onResource(j, data)
        if not alive(j) then return end
        local nameVar, successVar = data["ResourceName"], data["Success"]
        if not nameVar or not successVar then return end
        local item = j.byName[path(nameVar:GetString())]
        if not item or item.state ~= "loading" then return end
        if successVar:GetBool() then
            -- 同路径可能由地图另以Texture2D加载；只接受本项实际Resource类型。
            local resourceVar = data["Resource"]
            local resource = resourceVar and resourceVar:GetPtr("Resource")
            if not resource or resource:GetTypeName() ~= item.type then return end
            item.state = "ready"
        else
            -- 失败无Resource无法核实type，保守降级失败；绝不放宽开始门禁（本就没有）。
            item.state = "failed"
        end
        -- 不在资源回调里再发资源请求，避免同步事件重入与一帧提交整张清单。
    end
    local function begin(j)
        local snapshot = j.snapshot or runtime.snapshot()
        j.fingerprint = config(snapshot)
        j.items, j.byName = entries(j.list or defaultList(snapshot))
        j.snapshot, j.list = nil, nil
        j.status, j.downloadPending = "downloading", true
        j.scope:SubscribeToEvent("ResourceBackgroundLoaded", function(_, _, data) onResource(j, data) end)
        local names = {}
        for _, item in ipairs(j.items) do names[#names + 1] = item.name end
        if #names == 0 then j.downloadPending = false; j.status = "loading"; return end
        -- session和pending先登记；DownloadResources可能同步调用完成回调。
        local group = runtime.cache:DownloadResources(names, function(success, failedCount)
            if not alive(j) or not j.downloadPending then return end
            j.downloadPending = false
            j.downloadSuccess, j.downloadFailedCount = success == true, failedCount or 0
            j.status = "loading" -- 下载成功也不是资源ready；失败仍逐项best effort。
        end)
        if alive(j) then j.downloadGroup = group end
    end
    local function update(j)
        if not alive(j) or runtime.frame() <= j.startFrame then return end
        -- 同帧重复Update/重入不多发请求；此scope独立于被保护/暂停的游戏FrameLoop。
        local frame = runtime.frame()
        if j.lastFrame == frame then return end
        j.lastFrame = frame
        if runtime.clock() - j.startedAt >= TIMEOUT_MS then
            finish(j, "timed_out", "预热超时，停止本session监听，资源按正常DWP继续")
            return
        end
        if j.status == "queued" then begin(j); return end
        if j.downloadPending then return end
        for _, item in ipairs(j.items) do
            if item.state == "queued" then
                -- GetExistingResource不触发加载；非空仅作cached，不能当真资源成功回执。
                if runtime.cache:GetExistingResource(item.type, item.name) then
                    item.state = "cached"
                else
                    item.state = "loading" -- 必须先登记，BackgroundLoadResource也可能同步发事件。
                    local ok, accepted = pcall(function()
                        return runtime.cache:BackgroundLoadResource(item.type, item.name, true)
                    end)
                    if item.state == "loading" and (not ok or accepted ~= true) then
                        item.state = runtime.cache:GetExistingResource(item.type, item.name) and "cached" or "failed"
                    end
                end
                break -- 每Update最多一个提交，不改全局cache收尾预算。
            end
        end
        settle(j)
    end

    --- snapshot为纯值{packId,mapW,mapH,bitmapW,bitmapH,provinceIdPath,terrainShadePath,mods={id,version}[]}。
    --- list为最多8项{type="Image"|"Texture2D",name,optional?}；省份ID Image应排第一。
    --- 不传参数时下个Update才读当前MapPack/ModManager。每次start都是新运行时代次。
    function api.start(snapshot, list)
        api.stop()
        generation = generation + 1
        local j = { generation = generation, status = "queued", active = true, items = {}, byName = {},
            snapshot = snapshot, list = list, startedAt = runtime.clock(), startFrame = runtime.frame() }
        current, last = j, j
        local ok, err = pcall(function()
            j.node, j.scope = runtime.createScope()
            j.scope:SubscribeToEvent("Update", function()
                local updated, message = pcall(update, j)
                if not updated then finish(j, "failed", tostring(message)) end
            end)
        end)
        if not ok then finish(j, "failed", tostring(err)) end
        return j.generation
    end
    function api.stop()
        if current then finish(current, "stopped", "退出／换包／开始，作废本session") end
        -- 不CancelDownloadGroup、不ReleaseResource，不触碰其他下载或全局cache。
    end
    function api.getStatus()
        local j = current or last
        if not j then return { status = "idle", total = 0, ready = 0, cached = 0, failed = 0, gpuReady = false } end
        local out = { status = j.status, generation = j.generation, fingerprint = j.fingerprint,
            reason = j.reason, elapsedMs = j.elapsedMs or math.max(0, runtime.clock() - j.startedAt),
            downloadGroup = j.downloadGroup, downloadSuccess = j.downloadSuccess,
            downloadFailedCount = j.downloadFailedCount, total = #j.items,
            ready = 0, cached = 0, failed = 0, pending = 0, gpuReady = false, items = {} }
        for _, item in ipairs(j.items) do
            out.items[#out.items + 1] = { type = item.type, name = item.name, optional = item.optional, state = item.state }
            if item.state == "ready" then out.ready = out.ready + 1
            elseif item.state == "cached" then out.cached = out.cached + 1
            elseif item.state == "failed" then out.failed = out.failed + 1
            else out.pending = out.pending + 1 end
        end
        return out
    end
    return api
end

---@type table|nil
local singleton = nil
local function instance()
    if not singleton then singleton = M.create(runtimeDefaults()) end
    return singleton
end
function M.start(snapshot, list) return instance().start(snapshot, list) end
function M.stop() if singleton then singleton.stop() end end
function M.getStatus() return instance().getStatus() end
return M
