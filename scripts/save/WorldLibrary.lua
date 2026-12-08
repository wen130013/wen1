-- WorldLibrary.lua —— 「世界库」：可复用的世界模板（2026-10-29）
--
-- 与「游戏存档」的区别（用户明确要求分开）：
--   游戏存档 saves/slot_N.json  = 某一局的**全部状态**（年份/国库/战争/人物）
--   世界库   worlds/<id>.json   = **地图 + 势力布局**（可复用的世界模板）
--
-- 世界模板里没有"玩到第几年、国库多少"这类进度信息，所以不能当存档读；
-- 存档里虽然也有地图，但带着临时状态（围城、行军），也不适合当模板。
--
-- 目录结构：
--   worlds/index.json        列表索引（名字/简介/元数据/封面文件名）
--   worlds/<id>.json         世界数据（scenario 结构 + 地形参数）
--   worlds/<id>.png          封面缩略图（240×120，约 20KB）
--
-- 所有文件都由引擎 File 写入沙箱（user:// 等价），换设备不保留 —— 与存档同策略。

local M = {}

local DIR = "worlds"
local INDEX_PATH = DIR .. "/index.json"

--- 世界库索引条目
---@class WorldEntry
---@field id string
---@field name string
---@field desc string
---@field updatedAt string
---@field width integer
---@field height integer
---@field provinceCount integer
---@field factionCount integer
---@field coverFile string|nil
---@field kind string|nil       "world"（有势力）| "map"（只有地形）
---@field mapPack string|nil    底层地图包 id："eu4"（旧大陆）| "world"（新世界）
---@field slot integer|nil      固定格子位置

-- ---------------------------------------------------------------------------
-- 内部：文件与目录
-- ---------------------------------------------------------------------------
local function ensureDir()
    local fs = GetFileSystem()
    if fs and fs.DirExists and not fs:DirExists(DIR) then
        fs:CreateDir(DIR)
    end
end

--- 沙箱文件是否存在
---
--- ⚠️ 三次实测结论（2026-10-29，报错 "Could not open file .../worlds/index.json"）：
---   ① `File(path, FILE_READ)` 打开不存在的文件 → pcall 抓不到，但**引擎会打 ERROR**
---   ② `cache:Exists` 只查资源系统，不认沙箱文件 → 恒为 false
---   ③ `FileSystem:FileExists(相对路径)` 有效，且不报错 → **必须用它先判断**
---   所以这里是「先 FileExists 判断，再 File 打开」，顺序不能反。
---@param path string
---@return boolean
local function fileExists(path)
    local fs = GetFileSystem()
    if not fs then return false end
    local ok, ret = pcall(function() return fs:FileExists(path) end)
    return ok and ret == true
end
M._fileExists = fileExists

---@param path string
---@return table|nil
local function readJson(path)
    if not fileExists(path) then return nil end
    local f = File(path, FILE_READ)
    if not f or not f:IsOpen() then return nil end
    local text = f:ReadString()
    f:Close()
    if not text or text == "" then return nil end
    local ok, data = pcall(cjson.decode, text)
    if not ok or type(data) ~= "table" then
        print("[WorldLib] JSON 解析失败: " .. path)
        return nil
    end
    return data
end

---@param path string
---@param data table
---@return boolean ok
---@return string|nil reason
local function writeJson(path, data)
    local okEnc, text = pcall(cjson.encode, data)
    if not okEnc then return false, "序列化失败" end
    local f = File(path, FILE_WRITE)
    if not f or not f:IsOpen() then return false, "无法写入 " .. path end
    f:WriteString(text)
    f:Close()
    return true, nil
end

-- ---------------------------------------------------------------------------
-- 索引
-- ---------------------------------------------------------------------------
--- 读索引；不存在返回空索引
---@return table { version: integer, entries: WorldEntry[] }
function M.loadIndex()
    local idx = readJson(INDEX_PATH)
    if type(idx) ~= "table" or type(idx.entries) ~= "table" then
        return { version = 1, entries = {} }
    end
    return idx
end

---@param idx table
---@return boolean ok
---@return string|nil reason
local function saveIndex(idx)
    ensureDir()
    return writeJson(INDEX_PATH, idx)
end

--- 列出全部世界（按固定槽位排序，保证格子位置稳定）
---@return WorldEntry[]
function M.list()
    local idx = M.loadIndex()
    local arr = {}
    for _, e in ipairs(idx.entries) do arr[#arr + 1] = e end
    table.sort(arr, function(a, b)
        local sa = a.slot or 9999
        local sb = b.slot or 9999
        if sa ~= sb then return sa < sb end
        return tostring(a.updatedAt or "") > tostring(b.updatedAt or "")
    end)
    return arr
end

--- 按 id 取索引条目
---@param id string
---@return WorldEntry|nil
function M.get(id)
    local idx = M.loadIndex()
    for _, e in ipairs(idx.entries) do
        if e.id == id then return e end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 保存 / 载入 / 删除
-- ---------------------------------------------------------------------------

--- 生成一个新 id（时间戳 + 随机，避免同名覆盖）
---@return string
local function newId()
    local t = os.time and os.time() or 0
    local r = math.random(1000, 9999)
    return string.format("w%d%04d", t, r)
end

--- 当前时间字符串（ISO 风格，便于排序）
---@return string
local function nowStamp()
    local t = os.time and os.time() or 0
    if os.date then
        return os.date("%Y-%m-%dT%H:%M:%S", t)
    end
    return tostring(t)
end

--- 世界数据文件路径
---@param id string
---@return string
local function dataPath(id) return DIR .. "/" .. id .. ".json" end
---@param id string
---@return string
local function coverPath(id) return DIR .. "/" .. id .. ".png" end

--- 保存一个世界（id 为 nil 则新建）
--- @param entry table { id?, name, desc, scenario, meta }
--- @param coverImg Image|nil 封面图（会直接落盘为 PNG）
--- @return boolean ok
--- @return string|nil idOrReason
function M.save(entry, coverImg)
    if type(entry) ~= "table" or type(entry.scenario) ~= "table" then
        return false, "缺少世界数据"
    end
    ensureDir()

    local id = entry.id
    if not id or id == "" then id = newId() end

    local meta = entry.meta or {}
    local stamp = nowStamp()

    -- ① 落盘世界数据
    local okData, reason = writeJson(dataPath(id), entry.scenario)
    if not okData then return false, reason end

    -- ② 落盘封面（有就写，没有就沿用旧的）
    local coverFile = nil
    if coverImg then
        local p = coverPath(id)
        local okSave = pcall(function() coverImg:SavePNG(p) end)
        if okSave then coverFile = p end
    else
        local prev = M.get(id)
        if prev and prev.coverFile then coverFile = prev.coverFile end
    end

    -- ③ 更新索引
    local idx = M.loadIndex()
    local found = nil
    for _, e in ipairs(idx.entries) do
        if e.id == id then found = e break end
    end
    local rec = found or { id = id }
    rec.name = entry.name or rec.name or ("世界 " .. id)
    rec.desc = entry.desc or rec.desc or ""
    rec.updatedAt = stamp
    -- kind 决定载入界面归到哪一栏：
    --   world = 运行时生成的世界（真实地形碎片 + 自研切省）
    --   map   = 基于内置地图包（eu4 / world 等固定底图）
    rec.kind = entry.kind or rec.kind or meta.kind or "world"
    rec.mapPack = meta.mapPack or rec.mapPack
    rec.width = meta.width or rec.width or 0
    rec.height = meta.height or rec.height or 0
    rec.provinceCount = meta.provinceCount or rec.provinceCount or 0
    rec.factionCount = meta.factionCount or rec.factionCount or 0
    rec.coverFile = coverFile or rec.coverFile
    -- slot：固定格子位置（1..SLOT_COUNT）。用户要求"每用一个格子后面补一个空格，
    --   一直保持 12 格"——若按时间倒序排，新存的会挤到最前、格子位置乱跳，
    --   所以给每条记录分配一个稳定槽位，空位取最小未占用编号。
    if not rec.slot or rec.slot <= 0 then
        local taken = {}
        for _, e in ipairs(idx.entries) do
            if e ~= rec and e.slot and e.slot > 0 then taken[e.slot] = true end
        end
        local s = 1
        while taken[s] do s = s + 1 end
        rec.slot = s
    end
    if not found then idx.entries[#idx.entries + 1] = rec end

    local okIdx, reason2 = saveIndex(idx)
    if not okIdx then return false, reason2 end
    return true, id
end

--- 载入一个世界的 scenario 数据
---@param id string
---@return table|nil scenario
function M.load(id)
    local d = readJson(dataPath(id))
    if type(d) ~= "table" then return nil end
    return d
end

--- 删除一个世界（数据 + 封面 + 索引条目）
---@param id string
---@return boolean ok
function M.delete(id)
    local fs = GetFileSystem()
    local function rm(p)
        if not fileExists(p) then return end
        -- 优先用引擎的 Delete；没有时退回空写覆盖
        if fs and fs.Delete then
            local ok = pcall(function() fs:Delete(p) end)
            if ok then return end
        end
        local w = File(p, FILE_WRITE)
        if w then w:Close() end
    end
    rm(dataPath(id))
    rm(coverPath(id))
    local idx = M.loadIndex()
    local out = {}
    for _, e in ipairs(idx.entries) do
        if e.id ~= id then out[#out + 1] = e end
    end
    idx.entries = out
    local ok = saveIndex(idx)
    return ok
end

--- 把旧的单文件剧本迁移成世界库里的一条（只做一次）
---@return boolean migrated
function M.migrateLegacyScenario()
    if not fileExists("scenario.json") then return false end
    local idx = M.loadIndex()
    -- 已经迁移过就不重复
    for _, e in ipairs(idx.entries) do
        if e.legacy then return false end
    end
    local d = readJson("scenario.json")
    if type(d) ~= "table" then return false end
    local ok, id = M.save({
        name = "旧剧本",
        desc = "从单文件剧本自动迁移",
        scenario = d,
        meta = { width = 0, height = 0,
                 provinceCount = (function()
                     local n = 0
                     for _ in pairs(d.provinceStates or {}) do n = n + 1 end
                     return n
                 end)(),
                 factionCount = (function()
                     local n = 0
                     for _ in pairs(d.factions or {}) do n = n + 1 end
                     return n
                 end)() },
    })
    if not ok then return false end
    -- 打标记
    local idx2 = M.loadIndex()
    for _, e in ipairs(idx2.entries) do
        if e.id == id then e.legacy = true end
    end
    saveIndex(idx2)
    return true
end

return M
