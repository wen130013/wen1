------------------------------------------------------------------------
-- ModManager.lua — 模组管理（骨架版 v0.1 · 2026-09-13）
--
-- 设计见 docs/制作清单.md → A15「模组体系最终设计」。本文件只做**数据层**：
--   * 内置官方模组（本体）：写死在代码里，永远在最底、不可关闭
--   * 扫描 mods/ 目录：每个子目录一个模组（读 mod.json）
--   * 游玩集（playset）：命名组合 = 启用哪些模组；存 mods/playsets.json
--   * 依赖检查：缺前置 → 给出"缺谁 + 它是谁的前置"
--
-- ⚠️ 本版**不做真正的覆盖式加载**（那要等"数据化功课"，见清单 A6/A15）：
--    现在只是"登记 + 界面骨架"，enable/disable 只改内存里的启用标记。
--
-- mod.json 约定（明文，玩家可手改 → 高级作者可 git/批量）：
--   {
--     "id": "100237",              -- 平台自动发号（6 位），作者不能自选
--     "name": "诸子学派",
--     "version": "0.3",
--     "author": "玩家A",
--     "desc": "……",
--     "tags": ["玩法系统"],         -- 可多选；无法归类写 ["其他"]
--     "dependencies": ["100088"],  -- 前置模组 id（可带版本： "100088>=1.2"）
--     "requires_map": "eu4",       -- 可选：只对某张地图有意义
--     "requires_restart": false,   -- 可选：改了引擎级配置，需重启
--     "official": false,           -- 官方内容为 true（玩家伪造无意义，只用于显示标签）
--     "published_at": "2026-09-01",-- 可选：首次上线日期，用于"最新上线"排序
--     "updated_at": "2026-09-13"   -- 可选：最后更新日期，用于"最新更新"排序
--   }
--   ⚠️ 两个日期语义不同，不能互相顶替：
--     published_at = 第一次发布（之后不变）；updated_at = 最近一次改动（每次发版都变）。
--     老 mod.json 缺 published_at 时才回退用 updated_at（见 sortMods）。
------------------------------------------------------------------------

local ModManager = {}

ModManager.MODS_DIR = "mods"
ModManager.PLAYSETS_PATH = "mods/playsets.json"

-- 官方本体（不落文件；将来"本体官方化"时再搬到 mods/official/）
ModManager.BASE_ID = "000001"
ModManager.official = {
    id = ModManager.BASE_ID,
    name = "春秋霸业",
    version = "0.1.0",
    author = "官方",
    desc = "本体：地图 / 剧本 / 系统 / 数值",
    tags = { "官方" },
    official = true,
    locked = true,           -- 本体不可关闭（清单 A15 ②）
    dependencies = {},
    size_kb = 0,
    published_at = "2026-09-13",
    updated_at = "2026-09-13",
}

---@type table<string, table>
ModManager.mods_ = {}        -- id -> mod 记录
---@type table<string, table>
ModManager.playsets_ = {}    -- 名字 -> { name=, mods={id,...} }
ModManager.activePlayset_ = nil

-- 随本体发布的官方模组（写死在代码里，不依赖磁盘扫描）。
--   为什么不扫 mods/ 目录：打包后脚本从 pak 读，而 FileSystem:ScanDir 只扫磁盘，
--   两者不连通 → 真机上模组列表只剩本体。内置清单保证发布版也一定有这些模组。
--   磁盘 mods/ 里的玩家模组仍会被 scan() 扫到并合并进来。
--
-- 🔴 2026-11-13 重要：**新增官方模组必须同时写进下面这张表**，
--   否则打包后在手机上它根本不会出现在模组面板里（ScanDir 读不到 pak）。
--   已用到的 id 汇总（scan 兜底也读这张表）：
--     100003 剧本编辑器 · 100004 科技树
--     100007 人物与官制 · 100008 变法与国策 · 100009 建筑与营造
--     100010 旧大陆地图 · 100011 世界地图（数据模组）· 100012 历史事件 · 100013 治安与民心
--     100015 外交与密谋（2026-11-16：原 100006 阴谋已并入这里）
--
-- 🔴 2026-11-21：删除「真实地形底图」（100002）。
--   它宣称"给地图加地形明暗"，但接入代码从未写完（eu4.lua 的
--   TERRAIN_SHADE_PATH 一直是注释状态、模组的 jpg 全仓 0 引用）；
--   唯一实际生效的作用是被接进了程序化世界的渲染，覆盖掉
--   renderTerrain 的河流/湖泊/雪线判定。删除后生成世界固定走 renderTerrain。
--   旧游玩集里的 "100002" 会在 loadPlaysets 时被丢弃。
--
-- 🔴 2026-11-16：模组 100006「阴谋」已并入 100015「外交与密谋」。
--   阴谋不拥有任何自己的数据（它改的全是外交关系表和人物字段），
--   不是独立玩法。旧存档/旧游玩集里残留的 "100006" 会在 loadPlaysets 时被丢弃。
ModManager.BUILTIN_MOD_IDS = { "100003", "100004", "100007",
    "100008", "100009", "100010", "100011", "100012", "100013", "100015" }

ModManager.builtin = {
    -- ⚠️ 2026-11-11：删除「全球地形预览」（100001）。
    -- ⚠️ 2026-11-21：删除「真实地形底图」（100002），原因见上面的注释。
    -- 2026-11-13：与磁盘 mods/<id>/mod.json 对齐，并补齐 100004/100006/100007。
    --   打包后 ScanDir 读不到 pak 内的 mod.json，所以这里的定义就是**发布版的真身**。
    --   改这些模组的名字/描述时，两边都要改（或改用 MOD_DEFS 单一来源）。
    {
        id = "100003",
        name = "剧本编辑器",
        version = "1.0",
        author = "官方",
        desc = "在主菜单打开剧本编辑器：随机生成世界、划分省份与领土、调整势力。"
            .. "属于开发工具，关闭后主菜单入口消失，不影响正常游玩。",
        tags = { "工具" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-11",
        updated_at = "2026-11-11",
    },
    {
        id = "100004",
        name = "科技树",
        version = "1.0",
        author = "官方",
        desc = "六类科技研究（财富/民生/武备/文治/制度/外交）。关闭后：不能研究、"
            .. "没有科技加成、科技面板入口消失。经济、战争、外交照常。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-12",
        updated_at = "2026-11-12",
    },
    {
        id = "100007",
        name = "人物与官制",
        version = "0.1",
        author = "官方",
        desc = "人物、官职、家族、考课、地方财政、郡县，以及游侠（无国籍的自由人）。"
            .. "关闭后变为「纯国家」模式：没有官员、没有家族、没有游侠、没有继承，"
            .. "国家靠制度和地形运转。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-13",
        updated_at = "2026-11-14",
    },
    {
        id = "100008",
        name = "变法与国策",
        version = "0.1",
        author = "官方",
        desc = "四条政策光谱轴（税率、经济、内政、军事）可以左右挪动立场，"
            .. "另有一次性大决策「变法改革」。关闭后变为「无国策」模式："
            .. "政策面板入口消失、所有政策加成归零、变法不再触发，"
            .. "但存档里已有的政策设置会保留，重新启用后自动恢复生效。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-14",
        updated_at = "2026-11-14",
    },
    {
        id = "100009",
        name = "建筑与营造",
        version = "0.1",
        author = "官方",
        desc = "在省份里营造各类建筑：产出金粮、提升城防与研究、扩充人口上限与征兵额度，"
            .. "并需要每月维护。关闭后变为「无营造」模式：建筑面板入口消失、"
            .. "所有建筑加成为零、不再产生维护费、施工与修复停止，"
            .. "但存档里已有的建筑会保留，重新启用后自动恢复。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-14",
        updated_at = "2026-11-14",
    },
    -- ---- 地图模组（数据模组：只提供"一张图"，不含代码）----
    {
        id = "100010",
        name = "旧大陆地图",
        version = "1.0",
        author = "官方",
        desc = "欧亚非三个大陆的地图（2457 省）。完全空白，没有任何势力，"
            .. "全部省份都是未占领状态。玩家可以自己圈地、建立国家，"
            .. "也可以在编辑器里修改后另存为一个新世界。",
        tags = { "地图/剧本" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-14",
        updated_at = "2026-11-14",
    },
    {
        id = "100011",
        name = "世界地图",
        version = "1.0",
        author = "官方",
        desc = "世界地图（3359 省，含美洲与大洋洲）。完全空白，没有任何势力，"
            .. "全部省份都是未占领状态。玩家可以自己圈地、建立国家，"
            .. "也可以在编辑器里修改后另存为一个新世界。",
        tags = { "地图/剧本" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-14",
        updated_at = "2026-11-14",
    },
    {
        id = "100012",
        name = "历史事件",
        version = "0.1",
        author = "官方",
        desc = "每月按概率抽到的历史事件：天灾、人事、外交变局等，带选项与后果；"
            .. "也是变法改革的解锁来源（有人上书才出现在政策面板）。"
            .. "关闭后将不再触发任何事件，已有的临时修正效果保留，"
            .. "政策面板不再出现新的变法提议。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-15",
        updated_at = "2026-11-15",
    },
    {
        id = "100013",
        name = "治安与民心",
        version = "0.1",
        author = "官方",
        desc = "每个省份都有治安与民心：治安会自然松弛，可以花钱维护恢复；"
            .. "民心随税收、征粮、战乱升降，低于阈值会揭竿而起（民变、复国、自立）。"
            .. "关闭后不再有治安与民心玩法：两者恒定为平和状态，"
            .. "不产生民变，也不再有维护费。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-15",
        updated_at = "2026-11-15",
    },
    {
        id = "100015",
        name = "外交与密谋",
        version = "0.1",
        author = "官方",
        desc = "国家之间的软性往来：花钱改善关系、缔结同盟、单方面退盟、查看盟友列表。"
            .. "关闭后这些都不再有，但宣战、打仗、占领、停战割地照常运作，"
            .. "AI 仍会依据关系值决定是否开战。",
        tags = { "玩法系统" },
        dependencies = {},
        official = true,
        defaultOn = true,
        published_at = "2026-11-15",
        updated_at = "2026-11-15",
    },
}

-- ---------------------------------------------------------------------------
-- 内部：文件读写（照 SaveManager 的写法）
-- ---------------------------------------------------------------------------
--- 把 mods 根目录下的路径换算成候选读取路径。
--- mods/ 既可能是磁盘目录（"mods/x/mod.json"），也可能被构建当成独立资源根
--- 而剥掉前缀（"x/mod.json"）。两种都要能读，否则打包后模组列表只剩本体。
---@param path string
---@return string[]
local function candidatePaths(path)
    local out = { path }
    local stripped = path:match("^" .. ModManager.MODS_DIR .. "/(.+)$")
    if stripped then out[#out + 1] = stripped end
    return out
end

--- 读第一个存在的候选路径
---@param path string
---@return table|nil
local function readJson(path)
    for _, p in ipairs(candidatePaths(path)) do
        if fileSystem and fileSystem.FileExists and fileSystem:FileExists(p) then
            local f = File(p, FILE_READ)
            if f and f:IsOpen() then
                local str = f:ReadString()
                f:Close()
                if str and str ~= "" then
                    local ok, data = pcall(cjson.decode, str)
                    if ok and type(data) == "table" then return data end
                end
            end
        end
    end
    return nil
end

local function writeJson(path, data)
    if fileSystem and fileSystem.DirExists and not fileSystem:DirExists(ModManager.MODS_DIR) then
        fileSystem:CreateDir(ModManager.MODS_DIR)
    end
    local f = File(path, FILE_WRITE)
    if not f or not f:IsOpen() then
        print("[Mod] ⚠️ 无法写入 " .. path)
        return false
    end
    f:WriteString(cjson.encode(data))
    f:Close()
    return true
end

-- ---------------------------------------------------------------------------
-- 依赖
-- ---------------------------------------------------------------------------
--- 解析 "100088>=1.2" 形式的依赖项
---@param dep string
---@return string id
---@return string|nil minVersion
local function splitDep(dep)
    local id, ver = tostring(dep):match("^([^>=]+)>=?([%d%.]+)$")
    if id then return id, ver end
    return tostring(dep), nil
end

--- 版本比较（够用即可：按点分段数字比较）
---@return boolean b 是否 >= a
local function versionGE(cur, want)
    if not want then return true end
    local function parts(s)
        local t = {}
        for n in tostring(s):gmatch("%d+") do t[#t + 1] = tonumber(n) end
        return t
    end
    local a, b = parts(cur or "0"), parts(want)
    for i = 1, math.max(#a, #b) do
        local x, y = a[i] or 0, b[i] or 0
        if x > y then return true end
        if x < y then return false end
    end
    return true
end

--- 某模组缺哪些前置（清单 A15 ④：缺才显示，且要说清"它是谁的前置"）
---@param mod table
---@return table[] missing { id=, needVersion=, forName= }
function ModManager.missingDeps(mod)
    ModManager.init()
    local missing = {}
    for _, dep in ipairs(mod.dependencies or {}) do
        local id, needVer = splitDep(dep)
        local have = ModManager.mods_[id]
        if not have then
            missing[#missing + 1] = { id = id, needVersion = needVer, forName = mod.name }
        elseif not versionGE(have.version, needVer) then
            missing[#missing + 1] = {
                id = id, needVersion = needVer, forName = mod.name,
                haveVersion = have.version,
            }
        end
    end
    return missing
end

--- 全部模组里，有谁缺前置（用于列表上"缺 xxx（它是【某模组】的前置）"）
---@return table[] list
function ModManager.allMissing()
    local out = {}
    for _, m in pairs(ModManager.mods_) do
        for _, miss in ipairs(ModManager.missingDeps(m)) do
            out[#out + 1] = miss
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- 扫描磁盘上的模组
-- ---------------------------------------------------------------------------
--- 扫描 mods/<目录>/mod.json（目录名无所谓，以 mod.json 里的 id 为准）
function ModManager.scan()
    if not fileSystem or not fileSystem.ScanDir then return end
    -- 磁盘上没 mods/ 不代表没有模组：打包后 mods/ 被当成资源根，内容直接在根下。
    -- ⚠️ 2026-11-13 修：原来用 `DirExists("mods")` 二选一 ——
    --   打包后 mods/ 作为资源根**存在**（DirExists 为真），但里面是空的
    --   （实际内容在根下 100002/、100004/…），于是只扫了个空目录，
    --   模组面板里一个模组都不显示。
    --   现在：**两个根都扫**，按 id 去重（后扫到的覆盖先扫到的，同 id 等价）。
    local roots = { ModManager.MODS_DIR, "" }
    for _, root in ipairs(roots) do
        local ok, entries = pcall(function()
            return fileSystem:ScanDir(root, "", SCAN_DIRS, false)
        end)
        if ok and type(entries) == "table" then
            for _, item in ipairs(entries) do
                local dirName = (type(item) == "table") and (item.name or item.fileName) or item
                if type(dirName) == "string" and dirName ~= "." and dirName ~= ".." then
                    local base = (root == "") and dirName or (root .. "/" .. dirName)
                    local data = readJson(base .. "/mod.json")
                    if data and data.id then
                        data.dir = base
                        data.official = data.official or false
                        data.tags = data.tags or (data.category and { data.category }) or { "其他" }
                        ModManager.mods_[tostring(data.id)] = data
                    end
                end
            end
        end
    end
    print(string.format("[Mod] 扫描完成：%d 个玩家模组（扫了 mods/ 和根目录）",
        #ModManager.listMods() - 1))

    -- ⚠️ 2026-11-13 兜底：打包后 mods/ 变成虚拟资源根，ScanDir 可能**列不出子目录**
    --   （实测手机上只读到 builtin 里写死的那几个，磁盘模组一个都没有）。
    --   这里直接按「已知 id」尝试打开 <id>/mod.json —— 不依赖目录枚举，
    --   只依赖 FileExists，虚拟文件系统对它支持可靠得多。
    --
    --   ⚠️ 注意顺序：init() 里 loadBuiltin() 先于 scan()，此时 mods_[id] 已有 builtin 版本。
    --      所以这里**不是"缺了才补"，而是"磁盘有就用磁盘的覆盖 builtin"** ——
    --      磁盘版本更新（改名字/描述/版本号）时，以磁盘为准。
    --      磁盘读不到（真机 pak）就保留 builtin，这正是 builtin 存在的意义。
    local overrode = 0
    for _, id in ipairs(ModManager.BUILTIN_MOD_IDS or {}) do
        local data = readJson(id .. "/mod.json")
            or readJson(ModManager.MODS_DIR .. "/" .. id .. "/mod.json")
        if data and data.id then
            data.dir = id
            data.official = data.official or false
            data.tags = data.tags or (data.category and { data.category }) or { "其他" }
            ModManager.mods_[tostring(id)] = data
            overrode = overrode + 1
        end
    end
    if overrode > 0 then
        print(string.format("[Mod] 按 id 读取 %d 个官方模组（磁盘优先于内建）", overrode))
    end
end

-- ---------------------------------------------------------------------------
-- 游玩集（playset）
-- ---------------------------------------------------------------------------
local DEFAULT_PLAYSET = "标准"

--- 兜底：**一个文件夹都没有**时才建「标准」（首次运行 / 文件被清空）
--- ⚠️ 2026-09-14 修 bug：原来写的是"只要没有「标准」就建一个"，
---    结果用户把「标准」改名或删掉之后，它会在下次打开面板时**自己长回来**（还带着 ● 或空内容）。
---    「标准」是给新玩家的兜底，不是钉子户。
local function ensureDefaultPlayset()
    if next(ModManager.playsets_) == nil then
        -- 兜底游玩集同样带上内置官方模组；否则打包后读不到 playsets.json 时，
        -- 内置模组会因为没有启用记录而全部显示为关闭。
        local mods = { ModManager.BASE_ID }
        for _, m in ipairs(ModManager.builtin or {}) do
            if m.defaultOn then mods[#mods + 1] = tostring(m.id) end
        end
        ModManager.playsets_[DEFAULT_PLAYSET] = { name = DEFAULT_PLAYSET, mods = mods }
    end
    -- 当前指向的那个不存在了（被改名/删除）→ 落到第一个（listPlaysetNames 已保证「标准」优先）
    if not ModManager.activePlayset_ or not ModManager.playsets_[ModManager.activePlayset_] then
        ModManager.activePlayset_ = ModManager.listPlaysetNames()[1]
    end
end

function ModManager.loadPlaysets()
    local data = readJson(ModManager.PLAYSETS_PATH)
    if data and type(data.playsets) == "table" then
        for _, ps in ipairs(data.playsets) do
            if ps.name then
                -- map（2026-09-13）：这个文件夹用哪张地图（"地图跟着文件夹走"）
                -- 2026-11-16：丢掉已不存在的模组 id（如合并掉的 100006 阴谋），
                --   否则游玩集里会留一个永远点不亮、又不报错的幽灵条目。
                local mods = {}
                for _, mid in ipairs(ps.mods or {}) do
                    if ModManager.mods_[tostring(mid)] then
                        mods[#mods + 1] = mid
                    else
                        print("[Mod] 游玩集「" .. tostring(ps.name)
                            .. "」丢弃已不存在的模组: " .. tostring(mid))
                    end
                end
                ModManager.playsets_[ps.name] = { name = ps.name, mods = mods, map = ps.map }
            end
        end
        ModManager.activePlayset_ = data.active
    end
    ensureDefaultPlayset()
end

function ModManager.savePlaysets()
    local list = {}
    for _, ps in pairs(ModManager.playsets_) do
        list[#list + 1] = { name = ps.name, mods = ps.mods, map = ps.map }
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    writeJson(ModManager.PLAYSETS_PATH, { active = ModManager.activePlayset_, playsets = list })
end

---@return string
function ModManager.getActivePlayset()
    ModManager.init()
    ensureDefaultPlayset()
    return ModManager.activePlayset_
end

---@param name string
function ModManager.setActivePlayset(name)
    if not ModManager.playsets_[name] then return false end
    ModManager.activePlayset_ = name
    ModManager.savePlaysets()
    return true
end

--- 某个游玩集用哪张地图（"地图跟着文件夹走" —— 用户 2026-09-13 定稿）
---   没设过 → 回落到当前地图包（保证老档/新文件夹都有地图可用）
---@param name string|nil 默认当前游玩集
---@return string|nil mapId
function ModManager.getPlaysetMap(name)
    ModManager.init()
    name = name or ModManager.getActivePlayset()
    local ps = ModManager.playsets_[name]
    if ps and ps.map then return ps.map end
    local MapPack = require("data.MapPack")
    return MapPack.activeId
end

--- 设置某个游玩集用的地图
---@param name string
---@param mapId string
---@return boolean ok
function ModManager.setPlaysetMap(name, mapId)
    local ps = ModManager.playsets_[name]
    if not ps or not mapId then return false end
    ps.map = mapId
    ModManager.savePlaysets()
    print(string.format("[Mod] 游玩集「%s」的地图 → %s", name, mapId))
    return true
end

---@return string[]
function ModManager.listPlaysetNames()
    local names = {}
    for n in pairs(ModManager.playsets_) do names[#names + 1] = n end
    table.sort(names)
    -- 「标准」永远钉在第一行（用户 2026-09-14 定："把我那个标准的改到最上方"）
    --   注意：deletePlayset 删掉当前项后取 names[1] 兜底，钉住后兜底就是「标准」，正合适
    for i, n in ipairs(names) do
        if n == DEFAULT_PLAYSET and i > 1 then
            table.remove(names, i)
            table.insert(names, 1, n)
            break
        end
    end
    return names
end

--- 新建游玩集（自动把本体放进去）
---@param name string
---@return boolean ok
function ModManager.createPlayset(name)
    if not name or name == "" or ModManager.playsets_[name] then return false end
    ModManager.playsets_[name] = { name = name, mods = { ModManager.BASE_ID } }
    ModManager.savePlaysets()
    return true
end

--- 新建时保留地图：复制一份游玩集（模组清单 + 地图都抄）
---@param srcName string
---@param newName string
---@return boolean ok
function ModManager.duplicatePlayset(srcName, newName)
    local src = ModManager.playsets_[srcName]
    if not src or not newName or newName == "" or ModManager.playsets_[newName] then return false end
    local mods = {}
    for i, id in ipairs(src.mods or {}) do mods[i] = id end
    ModManager.playsets_[newName] = { name = newName, mods = mods, map = src.map }
    ModManager.savePlaysets()
    return true
end

--- 重命名（模组清单/地图跟着走；如果是当前游玩集，当前也跟着改）
---@param oldName string
---@param newName string
---@return boolean ok
function ModManager.renamePlayset(oldName, newName)
    local ps = ModManager.playsets_[oldName]
    if not ps or not newName or newName == "" or ModManager.playsets_[newName] then return false end
    ModManager.playsets_[newName] = { name = newName, mods = ps.mods, map = ps.map }
    ModManager.playsets_[oldName] = nil
    if ModManager.activePlayset_ == oldName then
        ModManager.activePlayset_ = newName
    end
    ModManager.savePlaysets()
    return true
end

--- 删除（不允许删最后一个：至少要留一个能开局）
---@param name string
---@return boolean ok
function ModManager.deletePlayset(name)
    if not ModManager.playsets_[name] then return false end
    if #ModManager.listPlaysetNames() <= 1 then return false end
    ModManager.playsets_[name] = nil
    if ModManager.activePlayset_ == name then
        ModManager.activePlayset_ = ModManager.listPlaysetNames()[1]
    end
    ModManager.savePlaysets()
    return true
end

--- 当前游玩集里是否启用了某模组
---@param id string
function ModManager.isEnabled(id)
    ModManager.init()
    local ps = ModManager.playsets_[ModManager.getActivePlayset()]
    if not ps then return false end
    for _, mid in ipairs(ps.mods or {}) do
        if mid == id then return true end
    end
    return false
end

--- 某模组在**指定游玩集**里是否启用（不传 = 当前使用中的那个）。
---   2026-11-14：游玩集面板要能同时显示"我正在编辑哪套"，所以需要按名字查。
---@param id string
---@param playsetName string|nil
---@return boolean
function ModManager.isEnabledIn(id, playsetName)
    ModManager.init()
    local target = playsetName or ModManager.getActivePlayset()
    local ps = ModManager.playsets_[target]
    if not ps then return false end
    for _, mid in ipairs(ps.mods or {}) do
        if mid == id then return true end
    end
    return false
end

--- 启用/禁用某模组（本体锁定不可关）
---@param id string
---@param on boolean
---@param playsetName string|nil 要改哪个游玩集；nil = 当前正在使用的那个（旧行为）
---@return boolean ok
---@return string|nil reason
function ModManager.setEnabled(id, on, playsetName)
    local mod = ModManager.mods_[id]
    if not mod then return false, "模组不存在" end
    if mod.locked and not on then return false, "本体不可关闭" end
    if on and #ModManager.missingDeps(mod) > 0 then
        return false, "缺前置模组，不能启用"
    end
    -- 2026-11-14：显式指定游玩集（P 社式）—— 游玩集面板里"选中哪个就改哪个"，
    --   不必先切过去。不传 playsetName 时保持旧行为（改当前使用中的那个）。
    local target = playsetName or ModManager.getActivePlayset()
    local ps = ModManager.playsets_[target]
    if not ps then return false, "游玩集不存在：" .. tostring(target) end
    ps.mods = ps.mods or {}
    for i = #ps.mods, 1, -1 do
        if ps.mods[i] == id then table.remove(ps.mods, i) end
    end
    if on then ps.mods[#ps.mods + 1] = id end
    ModManager.savePlaysets()
    return true
end

-- ---------------------------------------------------------------------------
-- 查询
-- ---------------------------------------------------------------------------
--- 全部模组（本体永远第一）
---@return table[]
function ModManager.listMods()
    ModManager.init()
    local list = {}
    for _, m in pairs(ModManager.mods_) do
        list[#list + 1] = m
    end
    table.sort(list, function(a, b)
        if a.official ~= b.official then return a.official end
        if a.locked ~= b.locked then return a.locked end
        return tostring(a.name) < tostring(b.name)
    end)
    return list
end

--- 取用于排序的日期（YYYY-MM-DD 字符串可直接字典序比较）
---   老 mod.json 只有 updated_at：缺 published_at 时回退用它，避免老包排到最后
---@param m table
---@param field "published_at"|"updated_at"
---@return string
local function dateOf(m, field)
    return tostring(m[field] or m.updated_at or "")
end

--- 按排序键排列（本体钉最前、官方优先这两条对所有排序都成立）
---@param list table[] 会被原地排序
---@param sortKey string "最热门"|"最新更新"|"最新上线"
---@return table[]
function ModManager.sortMods(list, sortKey)
    -- 「最热门」暂无下载/订阅统计，暂以 updated_at 倒序代用（2026-11-01 用户指定）；
    --   与「最新更新」结果相同，接入分发后端后再换成真正的热度字段。
    local field = (sortKey == "最新上线") and "published_at" or "updated_at"
    table.sort(list, function(a, b)
        if a.locked ~= b.locked then return a.locked end
        if a.official ~= b.official then return a.official end
        return dateOf(a, field) > dateOf(b, field)
    end)
    return list
end

--- 按类型标签过滤（"全部" = 不过滤；"官方" = official）
---@param tag string
---@return table[]
function ModManager.listByTag(tag)
    local all = ModManager.listMods()
    if not tag or tag == "全部" then return all end
    local out = {}
    for _, m in ipairs(all) do
        if tag == "官方" then
            if m.official then out[#out + 1] = m end
        else
            for _, t in ipairs(m.tags or {}) do
                if t == tag then out[#out + 1] = m break end
            end
        end
    end
    return out
end

--- 装入随本体发布的内置模组（不依赖磁盘/pak 扫描）
function ModManager.loadBuiltin()
    for _, m in ipairs(ModManager.builtin or {}) do
        ---@type table<string, any>
        local rec = {}
        for k, v in pairs(m) do rec[k] = v end
        rec.official = true
        if not rec.tags then rec.tags = { "其他" } end
        ModManager.mods_[tostring(rec.id)] = rec
    end
end

--- 重新扫一遍 mods/（**导入模组包之后**必须调，不然新模组要重启才看得到）
---   init() 有幂等锁，所以单独给一个能重复调的
function ModManager.rescan()
    ModManager.mods_ = {}
    ModManager.mods_[ModManager.official.id] = ModManager.official
    ModManager.loadBuiltin()
    ModManager.scan()
    print(string.format("[Mod] 重扫：模组 %d 个（含本体）", #ModManager.listMods()))
end

--- 初始化（主菜单建立时调用一次）
function ModManager.init()
    if ModManager.inited_ then return end      -- 幂等：任何入口重复调用都安全
    ModManager.inited_ = true
    ModManager.mods_ = {}
    ModManager.mods_[ModManager.official.id] = ModManager.official
    ModManager.loadBuiltin()
    ModManager.scan()
    ModManager.loadPlaysets()
    print(string.format("[Mod] 初始化：模组 %d 个（含本体），游玩集 %d 个，当前 = %s",
        #ModManager.listMods(), #ModManager.listPlaysetNames(), ModManager.getActivePlayset()))
end

return ModManager
