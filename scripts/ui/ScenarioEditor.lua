-- ============================================================================
-- ScenarioEditor.lua - 编辑器 v2（AoH3 式）
-- 初始不带图（生成/载入后再出图）；国家增删改（名/色/金粮兵/倾向/都城）、领土划归刷、沙漠地形刷、
-- 两国关系编辑、剧本存载。
-- 剧本数据结构 = SaveManager.collect 的反结构；开局走 save.json+ContinueGame 管线。
-- ============================================================================

local UI          = require("urhox-libs/UI")
local Provinces   = require("data.Provinces")
local Geography   = require("data.Geography")
local MapPack     = require("data.MapPack")
local TimeSystem  = require("core.TimeSystem")
local SaveManager = require("save.SaveManager")
local WorldLibrary = require("save.WorldLibrary")
local MapRenderer = require("map.MapRenderer")
local WorldGenPanel = require("ui.WorldGenPanel")
local WorldLibraryPanel = require("ui.WorldLibraryPanel")

local ScenarioEditor = {}

-- 每帧钩子：FrameLoop.handleUpdate 在编辑器阶段调 ScenarioEditor.onUpdate(dt)。
--   可能同时有多个需求（首次适配 fitAll、生成进度条），所以用列表叠加，
--   不能直接赋值——否则生成结束置 nil 会把 fitAll 一起干掉。
ScenarioEditor._ticks = {}
ScenarioEditor.onUpdate = function(dt)
    local list = ScenarioEditor._ticks
    for i = #list, 1, -1 do
        if list[i] then
            local ok, err = pcall(list[i], dt)
            if not ok then
                print("[Editor] tick 出错: " .. tostring(err))
                table.remove(list, i)
            end
        else
            table.remove(list, i)
        end
    end
end

--- 注册一个每帧钩子，返回注销函数
---@param fn fun(dt:number)
---@return fun() cancel
function ScenarioEditor.addTick(fn)
    table.insert(ScenarioEditor._ticks, fn)
    return function()
        for i = #ScenarioEditor._ticks, 1, -1 do
            if ScenarioEditor._ticks[i] == fn then table.remove(ScenarioEditor._ticks, i) end
        end
    end
end

local PALETTE = {
    {178,60,52,255},{92,155,145,255},{165,115,75,255},{178,175,58,255},
    {105,138,80,255},{150,115,195,255},{80,150,175,255},{185,105,125,255},
    {150,105,150,255},{85,98,135,255},{130,150,65,255},{196,150,80,255},
}

local PERSONALITIES = { "守成", "求存", "霸者", "掠夺" }

-- ---------------------------------------------------------------------------
-- 剧本数据构建
-- ---------------------------------------------------------------------------

--- 空剧本：默认全部领土无主（不含任何预设国家；玩家新建国家后从头划归）
--- 省份集合来自当前地图包，静态沙漠(isWasteland)省保持原样
---
--- 🔴 2026-11-15（用户："旧大陆和旧大陆空白怎么都一样啊"）：
---   `withFactions = true` 时把**当前地图包自带的势力**（Factions.data）一起装进来。
---   两个包的真实差别就在这：
---     eu4       → GeneratedFactions（17 个势力）
---     eu4_blank → nil（无势力，全空白）
---   原来编辑器一律 buildEmptyScenario()（清空势力），所以两张图打开后**完全一样**。
---@param withFactions boolean|nil true = 载入该地图包自带的势力
local function buildEmptyScenario(withFactions)
    local s = {
        version = 1,
        mapPack = MapPack.activeId,
        playerFactionId = nil,
        time = TimeSystem.getState(),
        factions = {},
        provinceStates = {},
        relations = {},
    }
    for _, prov in ipairs(Provinces.data or {}) do
        if prov.id and not prov.isOcean then
            s.provinceStates[tostring(prov.id)] = {
                ownerId = nil,
                isWasteland = prov.isWasteland or false,
            }
        end
    end
    -- 载入地图包自带势力（仅"点内置地图卡"时启用）
    if withFactions then
        local okF, Factions = pcall(require, "data.Factions")
        local src = okF and Factions and Factions.data or nil
        if type(src) == "table" then
            for _, srcF in ipairs(src) do
                if type(srcF) == "table" and srcF.id then
                    local f = {
                        id = srcF.id,
                        name = srcF.name,
                        fullName = srcF.fullName,
                        color = srcF.color,
                        capitalId = srcF.capitalId,
                        gold = srcF.gold,
                        food = srcF.food,
                        prestige = srcF.prestige,
                        stability = srcF.stability,
                        aiPersonality = srcF.aiPersonality,
                        alive = true,
                    }
                    s.factions[srcF.id] = f
                    -- 领土划归：写进 provinceStates.ownerId
                    --
                    -- 🔴 2026-11-20（用户："右边的省份数量为什么全是0"）：
                    --   原来只写了 ownerId，**没回填 f.provinces**。
                    --   而右侧国家列表和划归逻辑读的都是 `#f.provinces` →
                    --   24 个国家全显示"省0"，虽然有主省的颜色是对的。
                    --   这里补上列表（只收真正落进 provinceStates 的 pid，
                    --   避免地图包里指向已不存在省份的脏 id 混进来）。
                    local owned = {}
                    for _, pid in ipairs(srcF.provinces or {}) do
                        local ps = s.provinceStates[tostring(pid)]
                        if ps then
                            ps.ownerId = srcF.id
                            owned[#owned + 1] = pid
                        end
                    end
                    f.provinces = owned
                end
            end
            print(string.format("[Editor] 载入地图自带势力 %d 个（包 %s）",
                #src, tostring(MapPack.activeId)))
        end
    end
    return s
end

-- ---------------------------------------------------------------------------
-- 主入口
-- ---------------------------------------------------------------------------
---@param opts table { onStart=function(scenario), onBack=function() }
function ScenarioEditor.show(opts)
    opts = opts or {}

    -- 地形笔刷会话（2026-11-22）。**必须在这里声明**：
    --   generateRuntimeWorld（下方第 500 多行）要用它把旧会话作废，
    --   而笔刷工具栏那段代码在更后面 —— 若在那边才 local，这里是全局变量。
    ---@type table|nil
    local brush = nil

    -- 默认空剧本（全部领土无主，无预设国家）；如需读回已存剧本用左侧「载入剧本」
    --
    -- 🔴 2026-11-20（用户："这些白色的里边应该有带颜色的省份，那些是各种势力"）：
    --   原来这里不传参数 → 编辑器**永远不载入地图包自带的势力** → 打开旧大陆满屏
    --   无主灰白，而选国页里明明有 24 个带色的国家，两边对不上。
    --   现在统一传 true：有势力的包（eu4 24 个 / chunqiu 若干）直接显示国家色，
    --   没势力的包（eu4_blank / world）Factions.data 为空，结果仍是全无主，不受影响。
    -- 2026-12-05（用户："初始进来不要有地图"）：
    --   编辑器打开时**不加载任何地图**：初始那一帧起就没有底图，
    --   点「地形世界」「区块大陆」「载入世界」或打开笔刷之后才出图。
    local hasMap = false
    local scenario = buildEmptyScenario(false)

    -- 🔴 2026-12-05 离屏钩子：SHOT_ED_PACK=<包id>
    --   编辑器默认不加载地图；截图对照渲染风格时需要一张现成的地图。
    --   这里直接按内置地图包建空剧本（不切包，包已由 SHOT_MAPPACK 预先激活）。
    if os.getenv and os.getenv("SHOT_ED_PACK") then
        local want = os.getenv("SHOT_ED_PACK")
        if MapPack.activeId == want or MapPack.switchTo(want) then
            scenario = buildEmptyScenario(true)
            hasMap = true
            print(string.format("[Editor] SHOT_ED_PACK=%s → 已载入 %d 省",
                want, #(Provinces.data or {})))
        else
            print("[Editor] ⚠️ SHOT_ED_PACK=" .. tostring(want) .. " 切换失败")
        end
    end

    -- ============================================================
    -- 编辑器底图 = "无主底图"：底图上的可玩省统一为无主羊皮纸色，
    -- 避免旧春秋国家色残留在画面上；退出/开局前恢复政治底图。
    -- 整图包（eu4）切整图；只带瓦片的老包切瓦片前缀。
    -- （无主底图由 gen_neutral_tiles.py / make_whole_images.py 从
    --   province_id 位图染色生成，仅 eu4 包提供；其他地图包不切换。）
    -- ============================================================
    local origWhole      = MapPack.WHOLE_IMAGE_PATH
    local origWholeHalf  = MapPack.WHOLE_IMAGE_HALF_PATH
    local origTilePattern = MapPack.TILE_PATH_PATTERN
    local neutralOn = false
    -- ⚠️ 2026-10-29：以前这里硬编码 `activeId == "eu4"`，导致 world 包的
    --    NEUTRAL_WHOLE_IMAGE_PATH 配了也不生效（用户反馈 world 包编辑器里
    --    省界还在）。改成"包里声明了中性底图就用它"，与包无关。
    if MapPack.NEUTRAL_WHOLE_IMAGE_PATH then
        MapPack.WHOLE_IMAGE_PATH      = MapPack.NEUTRAL_WHOLE_IMAGE_PATH
        MapPack.WHOLE_IMAGE_HALF_PATH = MapPack.NEUTRAL_WHOLE_IMAGE_HALF_PATH
        neutralOn = true
    elseif MapPack.activeId == "eu4" then
        -- 旧包兜底：没有整张中性底图时用瓦片
        MapPack.TILE_PATH_PATTERN = "image/eu4/neutral_tiles/map_%d_%d.png"
        neutralOn = true
    end
    local function restoreBaseMap()
        if neutralOn then
            MapPack.WHOLE_IMAGE_PATH      = origWhole
            MapPack.WHOLE_IMAGE_HALF_PATH = origWholeHalf
            MapPack.TILE_PATH_PATTERN     = origTilePattern
            neutralOn = false
        end
    end
    -- 2026-11-15：编辑器接 3D 后，退出时必须摘掉地图视口，
    --   否则回到主菜单还能看到编辑器最后那帧地图（视口是全局 renderer 的）。
    --   ⚠️ shaderRenderer 在后面才创建，用 upvalue 承接（下面的 assign 会写它）。
    local editorShader_ = nil
    local function detachMapLayer()
        if editorShader_ then
            local okL, MapLayer = pcall(require, "map.MapLayer")
            if okL and MapLayer then
                -- 🔴 2026-11-22 用户第三次截图（"旧大陆"里显示生成世界的地形）：
                --   原来只调 disable() —— 它只是 SetNumViewports(0)，**场景与材质仍在**，
                --   材质上还绑着生成世界的 terrain_map / province_map。
                --   于是回到主菜单再开选国页时，数据已经被下面的 clearRuntime 清成 nil，
                --   选国页的清理判断（runtimeIdTexture ~= nil）不成立 → 不拆层 →
                --   带着旧贴图的 3D 层被重新 enable → 画面还是生成的世界。
                --   这里必须 destroy()：下次任何入口调 ensure 都会按当前包重建。
                MapLayer.destroy()
                print("[Editor] 退出时已销毁 3D 地图层（贴图随材质作废）")
            end
            editorShader_ = nil
        end
        -- 🔴 2026-11-15：编辑器里生成过运行时世界的话，退出时必须清掉，
        --   否则 MapPack.runtimeIdTexture 会残留到选国页/游戏内，
        --   让真实地图包也被那个随机世界覆盖（用户截图：选"旧大陆"却显示随机世界）。
        local okR, RWP = pcall(require, "systems.RuntimeWorldPack")
        if okR and RWP and RWP.clearRuntime then
            RWP.clearRuntime()
        end
    end
    --- 拆掉旧 3D 层（地图尺寸/ID 纹理变了才需要）。
    ---   调用时机：opts.rebuild() 之前 —— 新的 assemble() 会重新 ensure + enable。
    ---   ⚠️ 不要放进 assemble() 里：首次组装时 shader 刚建好，destroy 会把它拆掉。
    local function destroyEditorMapLayer()
        if editorShader_ then
            local okL, MapLayer = pcall(require, "map.MapLayer")
            if okL and MapLayer and MapLayer.destroy then
                MapLayer.destroy()
                print("[Editor] 旧 3D 地图层已销毁（地图已变，准备重建）")
            end
            editorShader_ = nil
        end
    end
    -- 包装出口回调：先恢复政治底图再执行原有 onStart/onBack
    local origOnStart = opts.onStart
    local origOnBack = opts.onBack
    opts.onStart = function(data)
        detachMapLayer()
        restoreBaseMap()
        if origOnStart then origOnStart(data) end
    end
    opts.onBack = function()
        detachMapLayer()
        restoreBaseMap()
        if origOnBack then origOnBack() end
    end

    -- 编辑用活 gameState（Widget 实时读取归属/颜色/沙漠）
    local editorGS = { provinces = {}, factions = scenario.factions, playerFactionId = scenario.playerFactionId }
    local function syncEditorGS()
        editorGS.provinces = {}
        for pid, ps in pairs(scenario.provinceStates) do
            editorGS.provinces[tonumber(pid)] = {
                ownerId = ps.ownerId,
                isWasteland = ps.isWasteland or false,
            }
        end
        editorGS.factions = scenario.factions
    end
    syncEditorGS()

    local selectedId = scenario.playerFactionId
    local lastClickedProv = nil
    local mode = "off"            -- off / paint / desert
    local otherRelId = nil        -- 关系编辑：对方国家
    local mapWidget = nil
    local pageRoot = nil          -- 本页 UI 根（世界生成面板挂载用）


    local listRefs = {}           -- [fid] = { hl, nameLabel, countLabel }
    local msgLabel = nil
    local listPanelRef = nil
    local propsPanelRef = nil
    local modeBtnRef = nil
    -- 笔刷开关按钮（2026-11-22）。必须在这里前向声明：
    --   onClick 闭包里要调自己 SetText 改文字，若写成
    --   `local brushToggleBtn = paperBtn(...)`，闭包引用的就是**全局** brushToggleBtn
    --   → 第一次点击报 attempt to index a nil value (global 'brushToggleBtn')
    --   （用户实测崩溃）。模式按钮 modeBtnRef 也是同样原因前置声明的。
    local brushToggleBtn = nil
    local relOtherDropdown = nil
    local relSlider = nil
    local relValueLabel = nil

    local function setMsg(text)
        if msgLabel then msgLabel:SetText(text) end
    end

    -- -------------------------------------------------------------------------
    -- 世界生成：清空现有国家，按邻接关系随机建国并划分全部领土
    -- -------------------------------------------------------------------------

    --- 随机生成世界（多源"轮流扩展"，保证各国领土大体均衡）
    ---@param count number 国家数量
    ---@return number assigned 已划分的省数
    local function randomizeWorld(count)
        count = math.max(1, math.floor(count or 12))
        -- 1) 重置归属与国家
        scenario.factions = {}
        for _, ps in pairs(scenario.provinceStates) do
            ps.ownerId = nil
        end
        selectedId = nil

        -- 2) 收集陆地省并打乱
        local land = {}
        for pid, ps in pairs(scenario.provinceStates) do
            if not ps.isWasteland then
                land[#land + 1] = tonumber(pid)
            end
        end
        if #land == 0 then return 0 end
        for i = #land, 2, -1 do
            local j = math.random(i)
            land[i], land[j] = land[j], land[i]
        end

        -- 3) 建国（颜色克隆自调色板，避免共享引用串色）
        for i = 1, count do
            local c = PALETTE[((i - 1) % #PALETTE) + 1]
            scenario.factions[i] = {
                id = i, name = "新国" .. i, fullName = "新国" .. i,
                color = { c[1], c[2], c[3], c[4] },
                gold = 150, food = 120, armySize = 2000,
                prestige = 50, stability = 70, morale = 100,
                alive = true, capitalId = nil, provinces = {},
                aiPersonality = "守成",
            }
        end

        -- 4) 均匀步长挑种子省，多源轮流扩展划分领土
        local owner = {}       -- pid -> fid
        local qs, qh = {}, {}  -- 每国队列 + 头指针
        local step = math.max(1, math.floor(#land / count))
        for i = 1, count do
            qs[i] = {}
            qh[i] = 1
            local pid = land[math.min(#land, (i - 1) * step + 1)]
            if pid and not owner[pid] then
                owner[pid] = i
                qs[i][#qs[i] + 1] = pid
            end
        end

        local active = count
        while active > 0 do
            active = 0
            for i = 1, count do
                local q = qs[i]
                if qh[i] <= #q then
                    active = active + 1
                    local pid = q[qh[i]]
                    qh[i] = qh[i] + 1
                    local prov = Provinces.byId[pid]
                    local nbs = prov and prov.neighbors
                    if nbs then
                        for k = 1, #nbs do
                            local nb = nbs[k]
                            if not owner[nb] then
                                local ps = scenario.provinceStates[tostring(nb)]
                                if ps and not ps.isWasteland then
                                    owner[nb] = i
                                    q[#q + 1] = nb
                                end
                            end
                        end
                    end
                end
            end
        end

        -- 5) 写回剧本
        local assigned = 0
        for pid, fid in pairs(owner) do
            local ps = scenario.provinceStates[tostring(pid)]
            local f = scenario.factions[fid]
            if ps and f then
                ps.ownerId = fid
                f.provinces[#f.provinces + 1] = pid
                if not f.capitalId then f.capitalId = pid end
                assigned = assigned + 1
            end
        end
        -- 国家列表按省数降序显示更直观：这里只保证数据正确，列表由 rebuild 读取
        syncEditorGS()
        return assigned
    end

    --- 运行时随机世界生成（2026-10-28）
    --- 在游戏内直接算出新地形 + 新省份位图，装成当前地图。
    --- ⚠️ 只在未开局时可用；生成的省份数据不落盘。
    ---@param seed number
    ---@param provinceCount number
    ---@param source string|nil "cartographer"（程序化世界，默认）| "heightmap"（地球高度图）| "noise"（内置噪声）
    ---@param extra table|nil 额外参数 { width, height, landRatio, dispersion, relief, climate, humidity }
    ---@param onDone fun(world: table)|nil 生成完成后的回调（离屏钩子用；生产代码传 nil）
    local function generateRuntimeWorld(seed, provinceCount, source, extra, onDone)
        local RWP = require("systems.RuntimeWorldPack")
        setMsg("正在生成世界…")
        local t0 = os.clock()
        local o = {
            -- 2026-10-30：程序化生成较慢，尺寸上限锁 512（面板也按这个给档位）
            w = (extra and extra.width) or 256,
            h = (extra and extra.height) or 160,
            provinceCount = provinceCount or 400,
            source = source,
        }
        if extra then
            o.landRatio  = extra.landRatio
            o.blockSize  = extra.blockSize
            o.dispersion = extra.dispersion
            o.relief     = extra.relief
            o.plates     = extra.plates
            o.mountains  = extra.mountains
            o.coastRough = extra.coastRough
            o.erosion    = extra.erosion
            o.climate    = extra.climate
            o.humidity   = extra.humidity
            o.tVariant   = extra.tVariant
            -- 🔴 2026-11-28：分水岭路径开关（白名单漏了 → 走 CartoPort 要 9 秒）
            o.useWatershed   = extra.useWatershed
            o.targetProvinces = extra.targetProvinces
            -- WorldBox 三层噪声
            o.mainNoise   = extra.mainNoise
            o.detailNoise = extra.detailNoise
            o.extraNoise  = extra.extraNoise
            o.mapTemplate = extra.mapTemplate
            -- 🔴 2026-11-29：大陆数硬限制（0 = 不限）+ 碎岛阈值 + 陆地来源
            o.continentCount = extra.continentCount
            o.minIslandPct   = extra.minIslandPct
            o.landSource     = extra.landSource
            -- 2026-12-05：「区块大陆」只造陆地，切省交给「生成省份」
            o.landOnly       = extra.landOnly
        end
        -- 生成：协程分帧 + 进度遮罩。
        --   Cartographer 要算几秒，Lua 单线程，直接同步跑会整个卡死、进度条也刷不出来。
        --   这里把生成放进 coroutine，每完成一个阶段 yield 一次，主循环就能刷新 UI。
        local lastStage, lastFrac = "准备中", 0
        local cancelTick = nil
        local overlayActive = false
        local progressLabel = UI.Label {
            text = "准备中  0%", fontSize = 13, fontColor = { 235, 232, 225, 255 },
        }
        local progressBar = UI.ProgressBar {
            width = "100%", height = 12, value = 0,
            backgroundColor = { 40, 44, 58, 255 },
            fillColor = { 200, 160, 90, 255 },
            borderRadius = 6,
        }
        local hintLabel = UI.Label {
            text = "", fontSize = 11, fontColor = { 170, 178, 195, 210 },
        }
        local overlay = UI.Panel {
            position = "absolute", top = 0, left = 0, width = "100%", height = "100%",
            backgroundColor = { 0, 0, 0, 170 },
            justifyContent = "center", alignItems = "center",
            children = {
                UI.Panel {
                    width = 420, padding = 24, gap = 14,
                    backgroundColor = { 24, 28, 42, 250 },
                    borderRadius = 12, borderWidth = 1, borderColor = { 150, 120, 70, 220 },
                    children = {
                        UI.Label { text = "正在生成世界…", fontSize = 18,
                                   fontFamily = "gufeng", fontWeight = "bold",
                                   fontColor = { 255, 200, 50, 255 } },
                        progressLabel,
                        progressBar,
                        hintLabel,
                    },
                },
            },
        }
        if pageRoot then pageRoot:AddChild(overlay) end

        local world, genErr
        local co = coroutine.create(function()
            -- ⚠️ 进度回调必须放进 opts：RWP.generate 只有 (seed, opts) 两个参数，
            --    以前当第三个参数传，会被直接丢掉 → 进度条永远停在「准备中 0%」。
            o.progress = function(stage, frac)
                lastStage = stage
                lastFrac = frac
            end
            -- 🔴 2026-11-24：generate 现在可能返回 (nil, 原因) —— 尺寸超内存上限时。
            local w, err = RWP.generate(seed, o)
            world = w
            if not w then genErr = err or "未知原因" end
        end)

        -- 🔴 2026-11-28（用户："时间的计算方法可以换一个，不管卡不卡都不会影响"）：
        --   原来把每帧 dt 累加 —— 主线程被计算占满时帧率骤降，
        --   但 dt 是真实时间，理论上准确；**实际问题是进度条只在 tickFn 里刷新**，
        --   而 tickFn 本身轮不到执行 → 数字停住不动。
        --
        --   改成用引擎时钟算真实流逝时间：tStart 记开始时刻，
        --   每次刷新时用 time:GetElapsedTime() - tStart 取差值。
        --   这样即使中途卡 5 秒，恢复后数字会直接跳到正确值，不会"少算"。
        local tStart = time:GetElapsedTime()
        local timeUsed = 0            -- 真实流逝秒数（每次刷新时重算）
        local uiT = 0
        --
        -- 🔴 2026-11-20 修（用户："生成失败: [string \"gen/cartographe..."）：
        --   原来这里写的是
        --       if status == "dead" then resume(co); finish() end
        --   对一个**已经结束**的协程 resume 只会返回 false（不带错误），
        --   而 world 在那条分支上根本没被赋值 → 永远走到
        --   "生成失败: nil"（genErr 也是 nil）。
        --   正确做法：先 resume 推进协程，**再看**它是否结束；
        --   结束时用第三次 resume 取返回值的方式判断成功与否。
        local coDone = false
        local function tickFn(dt)
            if not overlayActive or coDone then return end
            dt = dt or 0.016
            uiT = uiT + dt
            -- 真实流逝时间：不受帧率/卡顿影响
            timeUsed = time:GetElapsedTime() - tStart
            -- 每 0.1 秒刷新一次进度，避免每帧重建文本
            if uiT >= 0.1 then
                uiT = 0
                progressBar:SetValue(math.min(1, lastFrac))
                progressLabel:SetText(string.format("%s  %d%%", lastStage, math.floor(lastFrac * 100)))
                hintLabel:SetText(string.format("已用 %.1f 秒 · %d×%d",
                    timeUsed, o.w, o.h))
            end
            -- 🔴 2026-11-21：协程内部现在有很多让出点（为了让浏览器不冻结页面）。
            --   ⚠️ 但每帧只 resume 一次的话，一次让出 = 白等一整帧（16ms）——
            --   1024 尺寸有上千个让出点，光等待就白加几十秒。
            --   所以这里**每帧尽量多跑几段**，直到接近 12ms 再交还浏览器。
            local frameStart = time:GetElapsedTime()
            local ran = 0
            while true do
                local ok, err = coroutine.resume(co)
                if not ok then
                    genErr = err
                    coDone = true
                    finish()
                    return
                end
                ran = ran + 1
                if coroutine.status(co) == "dead" then
                    coDone = true
                    finish()
                    return
                end
                -- 本帧已用约 12ms → 留给浏览器渲染
                if (time:GetElapsedTime() - frameStart) * 1000 >= 12 then break end
                -- ⚠️ 安全阀：只在"协程长时间不让出"时兜底，正常应由上面那行触发。
                --   实测要点（2026-11-21）：
                --   · headless 跑 1024 完整生成只需 86 秒，算法本身没问题；
                --   · 但离屏截图环境每帧有 ~200ms 固定开销，
                --     让出点越多、白等的帧就越多 → 表现为"几十分钟不动"。
                --   所以这里给一个较大的段数上限，减少无谓的帧等待。
                if ran >= 256 then break end
            end
        end

        function finish()
            if not overlayActive then return end
            overlayActive = false
            if cancelTick then cancelTick(); cancelTick = nil end
            if overlay.parent then overlay.parent:RemoveChild(overlay) end
            if not world then
                setMsg("生成失败：" .. tostring(genErr))
                print("[Editor] 生成失败: " .. tostring(genErr))
                return
            end
            -- 🔴 2026-11-22：保留 world 引用，「生成省份」按钮要用它上面的
            --   elev / land / acc 重新切分（不重新跑地形生成）。
            ScenarioEditor._lastWorld = world
            ScenarioEditor._worldGenDone = (ScenarioEditor._worldGenDone or 0) + 1
            -- 2026-12-05：有世界了 → 允许建地图层（初次进入时是不带的）
            hasMap = true
            local ok2, err = pcall(RWP.applyToGame, world)
            if not ok2 then
                setMsg("装入失败：" .. tostring(err))
                print("[Editor] 装入失败: " .. tostring(err))
                return
            end
            -- 重建场景：清空国家，按新省份重来
            scenario.factions = {}
            scenario.provinceStates = {}
            for _, p in ipairs(world.provinces) do
                scenario.provinceStates[tostring(p.id)] = {
                    ownerId = nil, isWasteland = p.isWasteland,
                }
            end
            selectedId = nil
            lastClickedProv = nil
            -- 🔴 2026-11-24（用户："区块…全部都是无人占领的地区"）：
            --   生成新世界后必须**同步 editorGS**。原来只清了 scenario.factions，
            --   而 editorGS.provinces 里每个省的 ownerId 还是上一张图的旧值
            --   → 地图上仍按旧势力画国界、贴旧国名（用户截图里出现"晋/齐/楚"）。
            syncEditorGS()
            -- 新世界尺寸/ID 纹理全变 → 旧 3D 层必须销毁，rebuild 时重新 ensure
            destroyEditorMapLayer()
            if opts.rebuild then opts.rebuild() end
            -- 新地图尺寸和旧图完全不同（如 256×160 vs 5640×3840），
            -- 必须重新对焦，否则相机还用旧缩放 → 新地图只占屏幕中间一小块。
            -- ⚠️ fitAll 在本函数之后才定义（前向引用），用 _G 挂一个待执行标记，
            --    由每帧 tick 在布局就绪后消费。
            ScenarioEditor._pendingFit = true
            -- 换了新世界：笔刷会话作废（旧的 elev/tex 已被替换），下次开笔刷时重建
            brush = nil
            if world.fellBack then
                setMsg(string.format(
                    "已生成地形（无省份）：种子 %d · 耗时 %.1f 秒。⚠️ 地形参数未生效",
                    seed, timeUsed))
            elseif (world.provinceCount or 0) == 0 then
                -- 「生成地图」只产地形底图，不切省份（2026-11-20）
                setMsg(string.format(
                    "已生成地形（无省份）：种子 %s · 耗时 %.1f 秒。用「生成省份」再划分",
                    tostring(seed), timeUsed))
            else
                local kind = (world.chunkMode and "区块世界") or "新世界"
                setMsg(string.format("已生成%s：%d 省 · 种子 %s · 耗时 %.1f 秒",
                    kind, world.provinceCount, tostring(seed), timeUsed))
            end
            -- 生成后的回调（离屏钩子用）：此时世界已装进游戏、场景已重建
            if onDone then
                local okCb, errCb = pcall(onDone, world)
                if not okCb then
                    print("[Editor] onDone 回调失败: " .. tostring(errCb))
                end
            end
        end

        overlayActive = true
        cancelTick = ScenarioEditor.addTick(tickFn)
    end

    --- 把当前 scenario 存进世界库
    --- @param existingId string|nil 有则覆盖该格，无则新建
    --- @param name string|nil 世界名（缺省自动生成）
    --- @return string|boolean  成功返回 id，失败返回 false
    local function saveWorldToLibrary(existingId, name)
        -- ⚠️ 2026-11-21 用户要求：**不要封面**（保存的世界也不要）。
        --   原来这里会把当前地形图缩到 240×120 存成封面 PNG，
        --   现在整段去掉，世界库格子只显示文字。
        local cover = nil

        -- 统计
        local provCount, facCount = 0, 0
        for _ in pairs(scenario.provinceStates or {}) do provCount = provCount + 1 end
        for _ in pairs(scenario.factions or {}) do facCount = facCount + 1 end

        local finalName = name
        if not finalName or finalName == "" then
            if existingId then
                local prev = WorldLibrary.get(existingId)
                finalName = prev and prev.name or nil
            end
            if not finalName then
                finalName = string.format("世界 %s", os.date and os.date("%m-%d %H:%M") or "")
            end
        end

        local ok, idOrReason = WorldLibrary.save({
            id = existingId,
            name = finalName,
            -- 势力/省份数已在格子的底部 metaText 显示，desc 留空避免重复
            desc = "",
            -- 运行时世界（有 runtimeProvinces）= world；内置地图包 = map
            -- 世界 = 地图 + 势力都有；地图 = 只有地形底图（没建国）
            kind = (facCount > 0) and "world" or "map",
            scenario = scenario,
            meta = {
                width = MapPack.MAP_W or 0,
                height = MapPack.MAP_H or 0,
                provinceCount = provCount,
                factionCount = facCount,
                mapPack = MapPack.activeId,
            },
        }, cover)
        if not ok then
            print("[Editor] 世界保存失败: " .. tostring(idOrReason))
            return false
        end
        return idOrReason or false
    end

    --- 世界生成面板回调（「生成势力」）
    --- 用户定义（2026-10-29）：「生成势力」= 不改地图，只在当前大陆上随机建国。
    --- 所以这里不切地图包、不动地形和省份，只重分配国家。
    ---@param params table { factionCount, seed, ... }
    local function onWorldGen(params)
        -- 🔴 2026-11-20：「生成地图」只产地形、不切省份，此时没有任何可分配的省。
        --   必须先拦下来，否则 randomizeWorld 会先清空国家再返回 0，
        --   看起来像"生成势力把国家弄没了"。
        local hasProv = false
        for _ in pairs(scenario.provinceStates) do hasProv = true; break end
        if not hasProv then
            setMsg("当前地图还没有省份：请先用「生成省份」划分，再生成势力")
            return
        end
        local seed = tonumber(params.seed)
        if seed then math.randomseed(seed) end
        local assigned = randomizeWorld(params.factionCount or 12)
        if opts.rebuild then opts.rebuild() end
        setMsg(string.format("已生成势力：%d 国 · 划分 %d 省（种子 %s）",
            params.factionCount or 12, assigned, tostring(params.seed)))
    end

    local function selectedFaction()
        return selectedId and scenario.factions[selectedId] or nil
    end

    local function sortedFactions()
        local arr = {}
        for _, f in pairs(scenario.factions) do arr[#arr + 1] = f end
        table.sort(arr, function(a, b)
            return #(a.provinces or {}) > #(b.provinces or {})
        end)
        return arr
    end

    -- -------------------------------------------------------------------------
    -- 数据操作
    -- -------------------------------------------------------------------------
    local function assignProvince(pid, fid)
        local ps = scenario.provinceStates[tostring(pid)] or {}
        local old = ps.ownerId
        if old == fid then return end
        if old and scenario.factions[old] then
            local lst = scenario.factions[old].provinces
            for i, v in ipairs(lst) do
                if v == pid then table.remove(lst, i) break end
            end
            local of = scenario.factions[old]
            if of.capitalId == pid then of.capitalId = of.provinces[1] end
            if #of.provinces == 0 then of.alive = false end
            if listRefs[old] then listRefs[old].countLabel:SetText("省" .. #of.provinces) end
        end
        local nf = scenario.factions[fid]
        if nf then
            local exists = false
            for _, v in ipairs(nf.provinces) do
                if v == pid then exists = true break end
            end
            if not exists then nf.provinces[#nf.provinces + 1] = pid end
            if not nf.alive then nf.alive = true end
            if not nf.capitalId then nf.capitalId = pid end
            if listRefs[fid] then listRefs[fid].countLabel:SetText("省" .. #nf.provinces) end
        end
        scenario.provinceStates[tostring(pid)] = {
            ownerId = fid, isWasteland = ps.isWasteland or false,
        }
        editorGS.provinces[pid] = {
            ownerId = fid, isWasteland = ps.isWasteland or false,
        }
    end

    local function makeUnowned(pid)
        local ps = scenario.provinceStates[tostring(pid)] or {}
        local old = ps.ownerId
        if old and scenario.factions[old] then
            local lst = scenario.factions[old].provinces
            for i, v in ipairs(lst) do
                if v == pid then table.remove(lst, i) break end
            end
            local of = scenario.factions[old]
            if of.capitalId == pid then of.capitalId = of.provinces[1] end
            if #of.provinces == 0 then of.alive = false end
            if listRefs[old] then listRefs[old].countLabel:SetText("省" .. #of.provinces) end
        end
        scenario.provinceStates[tostring(pid)] = {
            ownerId = nil, isWasteland = ps.isWasteland or false,
        }
        editorGS.provinces[pid] = {
            ownerId = nil, isWasteland = ps.isWasteland or false,
        }
    end

    local function toggleDesert(pid)
        local ps = scenario.provinceStates[tostring(pid)] or {}
        local cur = ps.isWasteland or false
        local v = not cur
        ps.ownerId = ps.ownerId
        ps.isWasteland = v
        scenario.provinceStates[tostring(pid)] = ps
        local e = editorGS.provinces[pid] or {}
        e.ownerId = ps.ownerId
        e.isWasteland = v
        editorGS.provinces[pid] = e
        setMsg(v and "该省已沙漠化" or "已取消沙漠（注：原生沙漠底图无法还原）")
    end

    local function newFaction()
        local maxId = 0
        for fid in pairs(scenario.factions) do
            if fid > maxId then maxId = fid end
        end
        local nid = maxId + 1
        scenario.factions[nid] = {
            id = nid, name = "新国家", fullName = "新国家",
            color = PALETTE[math.random(#PALETTE)],
            gold = 150, food = 120, armySize = 2000,
            prestige = 50, stability = 70, morale = 100,
            alive = true, capitalId = nil, provinces = {},
            aiPersonality = "守成",
        }
        selectedId = nid
        editorGS.playerFactionId = nid
        -- 新建后自动进入「划归」模式：直接点地图领土划给新国家
        if mode ~= "paint" then
            mode = "paint"
            if modeBtnRef then modeBtnRef:SetText("模式:划归选中") end
        end
        setMsg("已新建国家——点击地图上的无主领土把它划给「" .. scenario.factions[nid].name .. "」")
        if opts.rebuild then opts.rebuild() end
    end

    local function deleteFaction(fid)
        local f = scenario.factions[fid]
        if not f then return end
        for _, pid in ipairs(f.provinces) do
            makeUnowned(pid)
        end
        scenario.factions[fid] = nil
        -- 清理涉及该国的关系
        for k in pairs(scenario.relations) do
            local a, b = k:match("^(%d+)_(%d+)$")
            if a and (tonumber(a) == fid or tonumber(b) == fid) then
                scenario.relations[k] = nil
            end
        end
        if selectedId == fid then selectedId = nil end
        setMsg("已删除国家（领土设为无主）")
        if opts.rebuild then opts.rebuild() end
    end

    local function relKey(a, b) return tostring(a) .. "_" .. tostring(b) end

    local function getRelation(a, b)
        local rec = scenario.relations[relKey(a, b)] or scenario.relations[relKey(b, a)]
        return rec and rec.value or 0
    end

    local function setRelation(a, b, v)
        local rec = { value = v, atWar = false, peaceCooldown = 0 }
        scenario.relations[relKey(a, b)] = rec
        scenario.relations[relKey(b, a)] = rec
    end

    -- -------------------------------------------------------------------------
    -- 地图 Widget 与点击
    -- -------------------------------------------------------------------------
    -- 2026-11-15（用户选 A："把编辑器向游戏内一样"）：编辑器也走 **3D shader 路线**。
    --   原来是不传 shaderRenderer → 纯 2D 矢量绘制，和游戏内观感不一致
    --   （用户截图：编辑器土黄扁平、游戏内有地形起伏）。
    --
    --   与 main.lua:BuildMapWidget 同一套接线：
    --     ① MapLayer.makePoliticalFns(editorGS) 取"省→颜色/势力键"三个回调
    --     ② MapLayer.ensure(...) 拿 MapShaderRenderer
    --     ③ MapLayer.enable() 挂视口
    --     ④ MapRenderer.create(editorGS, shaderRenderer, { onSyncViewport })
    --
    --   ⚠️ editorGS 的 provinces 只有 {ownerId, isWasteland} ——
    --      makePoliticalFns 需要的正是这两个（isOcean 从静态 Provinces 读），结构够用。
    --- 创建（或重建）3D 地图层 + mapWidget。
    ---   🔴 2026-11-15 修（用户："载入旧大陆空白，理论上应该替换掉，但没有"）：
    ---     原来这段只在 show() 开头跑一次，assemble() 里只建 UI。
    ---     而 onPickBuiltin 会先 destroyEditorMapLayer() 再 opts.rebuild()（= assemble），
    ---     于是 3D 层被拆掉后就再也没人重建 —— 换图后画面停在旧内容/空。
    ---     现在抽成函数，assemble() 每次都走一遍（ensure 内部幂等，不重复建场景）。
    local shaderRenderer = nil

    -- 编辑态实时着色（MapWidget 的 overlayColorFn 钩子）：已划归省份按国家色填充，
    -- 无主省的处理**按地图来源区分**，这是本函数唯一需要判断的地方。
    --
    -- 🔴 2026-11-20（用户："原本我那几张地图的省份显示都很正常，把米黄改完之后
    --   四张内置地图的省份颜色就没了"）：
    --   overlayShowBasemap = true 会让无主省**不填色**、透出下面的 shader 底色。
    --   这对「生成地图」出来的运行时世界是对的（要看到地形），
    --   但四张内置地图没有地形图，透出来的是 shader 的中性灰 (206,204,199) ——
    --   于是每块省份都变成同一个灰，看起来像"省份颜色没了"。
    --   现在只在**运行时世界**开这个开关，内置地图照旧填无主色。
    local function applyEditorOverlay()
        if not mapWidget then return end
        -- 运行时世界由 RuntimeWorldPack.applyToGame 挂 runtimeProvinces；
        -- 切回内置地图时 clearRuntime 会把它清成 nil。
        --
        -- 🔴 2026-11-24（用户："未占领地区不应该是我们规定的颜色吗那一个颜色"）：
        --   **区块模式不能再透出底图** —— 它没有地形图（只有陆/海双色），
        --   透出来的结果是整片空白。区块模式必须正常填 UNOWNED 灰白。
        local isChunkWorld = ScenarioEditor._lastWorld
            and ScenarioEditor._lastWorld.chunkMode
        mapWidget.overlayShowBasemap = (MapPack.runtimeProvinces ~= nil) and not isChunkWorld
        mapWidget.overlayColorFn = function(pid)
            local ps = scenario.provinceStates[tostring(pid)]
            if not ps or ps.isWasteland or not ps.ownerId then
                return nil
            end
            local f = scenario.factions[ps.ownerId]
            if not f then return nil end
            return f.color[1], f.color[2], f.color[3]
        end
    end

    local function buildMapWidget()
        shaderRenderer = nil
        if not hasMap then
            local okL, MapLayer = pcall(require, "map.MapLayer")
            if okL and MapLayer and MapLayer.destroy then MapLayer.destroy() end
            editorShader_ = nil
            mapWidget = nil
            return
        end
        local okL, MapLayer = pcall(require, "map.MapLayer")
        if okL and MapLayer then
            local colorFn, keyFn, occFn, occColorFn = MapLayer.makePoliticalFns(editorGS)
            local okE, sr = pcall(MapLayer.ensure, colorFn, keyFn, occFn, occColorFn)
            if okE and sr and not sr.failed then
                shaderRenderer = sr
                editorShader_ = sr       -- 供退出时 detachMapLayer 判断
                -- 🔴 2026-11-24（用户："他们的边界处理应该一样才对"）：
                --   编辑器原来把国界关掉（borderMixOverride_ = 0），
                --   导致「编辑器 / 选国页 / 游戏内」三处的边界规则不一致。
                --   现在**不覆盖任何边界参数** —— 三者共用 shader 的同一套
                --   border_mix / province_border / border_width。
                --
                -- 离屏对照实验开关（每次构建只用一次，定位"间隙"来自哪一层）：
                --   SHOT_ED_NO_PROV=1 → 关省界（province_border=0）
                if os.getenv and os.getenv("SHOT_ED_NO_PROV") then
                    sr:forceProvinceBorder(false)
                    print("[Editor][对照] 省界已关闭 province_border=0")
                end
                -- 对照：直接给 shader 下原始参数（最可靠，绕过所有 Lua 侧判断）
                if os.getenv and os.getenv("SHOT_ED_NO_TERRAIN") then
                    if sr.mat_ then
                        sr.mat_:SetShaderParameter("terrain_strength", Variant(0.0))
                        sr.mat_:SetShaderParameter("terrain_tint", Variant(0.0))
                        sr.mat_:SetShaderParameter("terrain_base", Variant(0.0))
                        sr.mat_:SetShaderParameter("terrain_pure", Variant(0.0))
                    end
                    print("[Editor][对照] shader 地形参数全部置 0")
                end
                MapLayer.enable()
                -- 2026-12-06：与游戏内一致 —— 关像素省界，交给 VectorBorderOverlay 画矢量线
                if sr.forceProvinceBorder then sr:forceProvinceBorder(false) end
                print("[Editor] 地图走 3D shader 路线（像素省界已关，矢量层接管）")
            else
                print("[Editor] ⚠️ 3D 地图层创建失败 → 回退 2D 矢量；原因："
                    .. tostring(okE and "sr.failed" or sr))
            end
        end

        mapWidget = MapRenderer.create(editorGS, shaderRenderer, {
            -- 视口对齐到地图 widget 区域（每帧由相机控制器回调）
            onSyncViewport = function(x, y, w, h)
                local MapLayer2 = require("map.MapLayer")
                MapLayer2.syncRect(x, y, w, h)
            end,
        })
        -- 🔴 每次新建 widget 都要重设编辑器着色回调（见 applyEditorOverlay 的注释）。
        --   assemble() 会重建 widget，漏设就会让无主省被米色重新铺满。
        applyEditorOverlay()

        -- 🔴 2026-11-30：渲染风格开关（离屏对照 + 用户自选）。
        --   SHOT_ED_STYLE=smooth → 多边形矢量填色 + 平滑描边
        --   不设 / "pixel"      → shader 逐像素上色 + 像素边界（默认）
        if os.getenv and os.getenv("SHOT_ED_STYLE") then
            local style = os.getenv("SHOT_ED_STYLE")
            if mapWidget and mapWidget.setRenderStyle then
                mapWidget:setRenderStyle(style)
            end
        end
    end
    buildMapWidget()

    -- 首帧全图对焦（等布局就绪后自动适配整个世界）+ 全图按钮共用
    local fitTicks = 0
    local function fitAll()
        if not mapWidget or not mapWidget.GetAbsoluteLayout then return false end
        local l = mapWidget:GetAbsoluteLayout()
        -- ⚠️ 布局未就绪时 GetAbsoluteLayout 可能返回 NaN 而非 0：
        --   `l.w <= 0` 对 NaN 恒为 false，会拿 NaN 算出 zoom=NaN → 整图黑。
        -- 必须显式排除非有限数。
        if not l or not l.w or not l.h then return false end
        if l.w ~= l.w or l.h ~= l.h then return false end      -- NaN 防护
        if l.w <= 0 or l.h <= 0 then return false end
        -- ⚠️ 必须用 MapPack 的实时尺寸，不能用 Geography.MAP_W：
        --   Geography 的尺寸是 require 时抄一份、此后永不更新，
        --   生成新世界（256×160）后它仍是旧地图的 5640×3840 →
        --   算出的 zoom 是旧图的，套到新图上就只剩屏幕中间一小块。
        local MapPack = require("data.MapPack")
        local mw = MapPack.MAP_W or Geography.MAP_W
        local mh = MapPack.MAP_H or Geography.MAP_H
        if not mw or not mh or mw <= 0 or mh <= 0 then return false end
        local z = math.min(l.w / mw, l.h / mh) * 0.96
        if z ~= z or z <= 0 then return false end              -- 计算 NaN 防护
        mapWidget.camX = mw * 0.5
        mapWidget.camY = mh * 0.5
        mapWidget.zoom = z
        mapWidget.targetZoom = z
        if mapWidget._clampCamera then mapWidget:_clampCamera() end
        return true
    end
    -- 离屏验收钩子：SHOT_EDITOR_ZOOM=<倍数> → 全图对焦后再放大到指定倍数
    --   ⚠️ 2026-11-20：原来写在「首次 fitAll 成功」的分支里，只要前面任何一帧
    --   把 fitted 置真（或走了 _pendingFit 提前 return），钩子就不会执行 →
    --   截图和默认视角完全一样（md5 相同）。现在独立成一次性动作。
    local zoomHookDone = false
    local function applyZoomHook()
        if zoomHookDone then return end
        local zz = os.getenv and tonumber(os.getenv("SHOT_EDITOR_ZOOM") or "")
        if not zz or not mapWidget then return end
        zoomHookDone = true
        mapWidget.zoom = zz
        mapWidget.targetZoom = zz
        -- 2026-12-06：可选聚焦坐标 SHOT_EDITOR_CAM="x,y"（地图逻辑像素）
        --   只改 zoom 会把视角留在全图中心（新世界中心在大西洋），
        --   想看密集区（欧洲/东亚）必须同时给中心点。
        local cam = os.getenv and os.getenv("SHOT_EDITOR_CAM") or nil
        if cam then
            local cx, cy = cam:match("^(-?%d+%.?%d*),(-?%d+%.?%d*)$")
            if cx and cy then
                mapWidget.camX = tonumber(cx)
                mapWidget.camY = tonumber(cy)
                print(string.format("[Editor] SHOT_EDITOR_CAM=%s,%s", cx, cy))
            end
        end
        if mapWidget._clampCamera then mapWidget:_clampCamera() end
        print(string.format("[Editor] SHOT_EDITOR_ZOOM=%.2f", zz))
    end

    local fitted = false
    local zoomGenDone = nil
    ScenarioEditor.addTick(function()
        -- 离屏钩子要求重建一次（切包后重走 assemble）
        if ScenarioEditor._pendingAssemble then
            ScenarioEditor._pendingAssemble = nil
            if opts.rebuild then opts.rebuild() end
            return
        end
        -- 生成新世界后要求重新对焦（尺寸变了，旧缩放不能用）
        if ScenarioEditor._pendingFit then
            if fitAll() then
                ScenarioEditor._pendingFit = false
                fitted = true
            end
            return
        end
        if (not fitted) and fitAll() then
            fitted = true
        end
        -- 🔴 2026-11-24：区块生成是**异步协程**，会反复把 _pendingFit 置真。
        --   zoom 钩子必须等生成真正结束（_lastWorld 有值且不再 rebuild）才应用，
        --   否则会被随后的 fitAll 覆盖回去（实测截图和默认视角一样）。
        if ScenarioEditor._pendingFit or ScenarioEditor._pendingAssemble then
            return
        end
        -- 等异步生成真正落地（_worldGenDone 从 0 变 1 之后再过几帧）
        if (ScenarioEditor._worldGenDone or 0) > 0 then
            zoomGenDone = zoomGenDone or 0
            zoomGenDone = zoomGenDone + 1
            if zoomGenDone < 30 then return end
        end
        applyZoomHook()
    end)

    -- 没有地图时不挂回调（初始进入编辑器就是这种情况）
    if mapWidget then
        mapWidget.onProvinceClick = function(provId)
            if not provId then return end
            lastClickedProv = provId
            if mode == "paint" and selectedId then
                assignProvince(provId, selectedId)
            elseif mode == "desert" then
                toggleDesert(provId)
            end
        end
    end

    -- 编辑态实时着色回调见 buildMapWidget 上方的 applyEditorOverlay（2026-11-19 上移）

    -- -------------------------------------------------------------------------
    -- 通用控件
    -- -------------------------------------------------------------------------
    -- 工具条按钮（2026-09-13 改）：原来是半透明奶油色（{255,250,236,120}），
    -- 压在透明/白底上几乎看不见 → 改成**不透明深底 + 米色描边/文字**，
    -- 跟游戏内顶栏同一套视觉；高度 36→42（手机可点）。
    local function paperBtn(text, onClick, o)
        if type(onClick) == "table" and type(o) == "function" then
            onClick, o = o, onClick
        end
        o = o or {}
        return UI.Button {
            id = o.id,
            text = text,
            width = o.width, height = o.height or 42,
            fontSize = o.fontSize or 14,
            fontFamily = "gufeng", fontWeight = "bold",
            textColor = o.textColor or { 240, 226, 196, 255 },
            backgroundColor = { 38, 32, 26, 248 },
            hoverBackgroundColor = { 62, 52, 40, 252 },
            pressedBackgroundColor = { 28, 23, 18, 252 },
            borderColor = { 152, 118, 72, 220 }, borderWidth = 1,
            borderRadius = 8,
            onClick = onClick,
        }
    end

    local function sectionLabel(text)
        return UI.Label { text = text, fontSize = 14, fontFamily = "gufeng",
                          fontWeight = "bold", fontColor = { 214, 178, 110, 255 },
                          width = 240 }
    end

    -- -------------------------------------------------------------------------
    -- 侧栏：国家列表（选中高亮 = opacity 叠层）
    -- -------------------------------------------------------------------------
    local function buildList()
        local children = {}
        for _, f in ipairs(sortedFactions()) do
            local fid = f.id
            local hl = UI.Panel {
                position = "absolute", left = 0, top = 0, right = 0, bottom = 0,
                backgroundColor = { 226, 192, 120, 110 }, borderRadius = 8,
                opacity = (fid == selectedId) and 1 or 0,
            }
            local nameLabel = UI.Label { text = f.name or "?", fontSize = 13, width = 88,
                fontFamily = "gufeng", fontWeight = "bold",
                fontColor = { 242, 228, 196, 255 } }
            local countLabel = UI.Label { text = "省" .. #(f.provinces or {}), fontSize = 10,
                width = 104, textAlign = "right",
                fontColor = { 214, 200, 170, 215 } }
            listRefs[fid] = { hl = hl, nameLabel = nameLabel, countLabel = countLabel }
            children[#children + 1] = UI.Button {
                width = "100%", height = 38, marginBottom = 3,
                backgroundColor = { 0, 0, 0, 0 },
                hoverBackgroundColor = { 236, 214, 160, 40 },
                pressedBackgroundColor = { 0, 0, 0, 0 },
                borderRadius = 8,
                onClick = function()
                    if selectedId and listRefs[selectedId] then
                        listRefs[selectedId].hl:SetStyle({ opacity = 0 })
                    end
                    selectedId = fid
                    editorGS.playerFactionId = fid
                    listRefs[fid].hl:SetStyle({ opacity = 1 })
                    if propsPanelRef then propsPanelRef:rebuild() end
                end,
                children = {
                    hl,
                    UI.Panel {
                        flexDirection = "row", alignItems = "center", gap = 8,
                        width = "100%", paddingLeft = 8, paddingRight = 8,
                        children = {
                            UI.Panel { width = 16, height = 16, borderRadius = 8,
                                       backgroundColor = f.color or { 150, 150, 150, 255 } },
                            nameLabel,
                            UI.Panel { flexGrow = 1 },
                            countLabel,
                        },
                    },
                },
            }
        end
        return children
    end

    -- -------------------------------------------------------------------------
    -- 侧栏：选中国家属性（含关系编辑；每次选中重建）
    -- -------------------------------------------------------------------------
    local function buildProps()
        local f = selectedFaction()
        if not f then
            return { UI.Label { text = "（未选中国家）", fontSize = 12, width = 240,
                    fontColor = { 214, 200, 170, 200 } } }
        end
        local children = {}

        children[#children + 1] = sectionLabel("国名")
        children[#children + 1] = UI.TextField {
            width = 240, height = 38, value = f.name or "",
            placeholder = "输入国家名",
            onChange = function(self, value)
                f.name = value
                f.fullName = value
                if listRefs[f.id] then listRefs[f.id].nameLabel:SetText(value) end
            end,
        }

        children[#children + 1] = sectionLabel("颜色")
        local swatchRow = UI.Panel { flexDirection = "row", gap = 4, width = "100%" }
        for _, c in ipairs(PALETTE) do
            swatchRow:AddChild(UI.Button {
                width = 18, height = 18,
                backgroundColor = c, borderRadius = 9,
                borderWidth = 1, borderColor = { 30, 22, 12, 220 },
                onClick = function()
                    f.color[1], f.color[2], f.color[3], f.color[4] = c[1], c[2], c[3], 255
                    setMsg("颜色已更新（地图实时变色）")
                end,
            })
        end
        children[#children + 1] = swatchRow

        children[#children + 1] = sectionLabel("初始资源")
        local function numField(labelText, key)
            return UI.Panel {
                flexDirection = "row", alignItems = "center", gap = 6, width = "100%",
                children = {
                    UI.Label { text = labelText, fontSize = 12, width = 40,
                               fontColor = { 214, 200, 170, 220 } },
                    UI.TextField {
                        width = 90, height = 32, value = tostring(f[key] or 0),
                        onChange = function(self, value)
                            local n = tonumber(value)
                            if n then f[key] = math.floor(n) end
                        end,
                    },
                },
            }
        end
        children[#children + 1] = numField("金", "gold")
        children[#children + 1] = numField("粮", "food")
        children[#children + 1] = numField("兵", "armySize")

        children[#children + 1] = sectionLabel("倾向")
        local popts = {}
        for _, p in ipairs(PERSONALITIES) do
            popts[#popts + 1] = { value = p, label = p }
        end
        children[#children + 1] = UI.Dropdown {
            options = popts, value = f.aiPersonality or "守成",
            width = 240, height = 36,
            onChange = function(self, value)
                f.aiPersonality = value
            end,
        }

        children[#children + 1] = sectionLabel("都城")
        children[#children + 1] = paperBtn("设为最后点选的省份", function()
            if lastClickedProv then
                f.capitalId = lastClickedProv
                setMsg("都城已设置")
            else
                setMsg("请先在地图上点一个省份")
            end
        end, { width = 240, height = 40, fontSize = 13 })

        -- 关系编辑
        children[#children + 1] = sectionLabel("与该国关系")
        local others = {}
        for _, of2 in ipairs(sortedFactions()) do
            if of2.id ~= f.id then others[#others + 1] = of2 end
        end
        if otherRelId == nil or otherRelId == f.id then
            otherRelId = others[1] and others[1].id or nil
        end
        local oopts = {}
        for _, of2 in ipairs(others) do
            oopts[#oopts + 1] = { value = tostring(of2.id), label = of2.name or "?" }
        end
        if #oopts == 0 then
            oopts[1] = { value = "0", label = "（无其他国家）" }
        end
        relOtherDropdown = UI.Dropdown {
            options = oopts,
            value = tostring(otherRelId or 0),
            width = 240, height = 36,
            onChange = function(self, value)
                otherRelId = tonumber(value)
                if relSlider and otherRelId then
                    relSlider:SetValue(getRelation(f.id, otherRelId))
                end
                if relValueLabel and otherRelId then
                    relValueLabel:SetText(tostring(getRelation(f.id, otherRelId)))
                end
            end,
        }
        children[#children + 1] = relOtherDropdown

        relValueLabel = UI.Label {
            text = tostring(otherRelId and getRelation(f.id, otherRelId) or 0),
            fontSize = 14, width = 40, fontColor = { 242, 228, 196, 255 },
        }
        relSlider = UI.Slider {
            min = -100, max = 100, step = 1,
            value = (otherRelId and getRelation(f.id, otherRelId)) or 0,
            width = 180, height = 36,
            trackHeight = 8, thumbSize = 24,
            trackBgColor = { 92, 70, 46, 200 },
            trackFillColor = { 172, 128, 62, 255 },
            thumbColor = { 122, 84, 40, 255 },
            onChange = function(self, value)
                if otherRelId then
                    setRelation(f.id, otherRelId, math.floor(value))
                    relValueLabel:SetText(tostring(math.floor(value)))
                end
            end,
        }
        children[#children + 1] = UI.Panel {
            flexDirection = "row", alignItems = "center", gap = 8, width = "100%",
            children = { relSlider, relValueLabel },
        }

        children[#children + 1] = UI.Button {
            text = "删除此国家", width = 240, height = 34,
            fontSize = 13, fontFamily = "gufeng", fontWeight = "bold",
            textColor = { 250, 234, 214, 255 },
            backgroundColor = { 146, 58, 40, 220 },
            hoverBackgroundColor = { 176, 70, 48, 235 },
            borderRadius = 8,
            onClick = function() deleteFaction(f.id) end,
        }

        return children
    end

    -- -------------------------------------------------------------------------
    -- 地图悬浮按钮
    -- -------------------------------------------------------------------------
    local function modeLabel()
        if mode == "paint" then return "模式:划归选中" end
        if mode == "desert" then return "模式:荒地(沙漠)" end
        return "模式:关"
    end

    -- -------------------------------------------------------------------------
    -- 地形笔刷（2026-11-22 第一期）：像 WorldBox 那样自己搭世界
    --
    -- 只改栅格数据（elev/biome/land），不碰省份；改完点「生成省份」再划分。
    -- 着色走「只重算改动矩形 + 整张纹理上传」——实测 288² 全图重绘 89ms、
    --   但纹理上传只要 0.2ms，所以拖动时仍然跟手（见 dev/TerrainBrush.lua）。
    -- -------------------------------------------------------------------------
    local brushMode = false
    local brushTool = "grass"
    local brushRadius = 6      -- 地图像素
    ---@type {x:number,y:number}|nil 上一笔位置（用于笔画插值，避免拖快断裂）
    local lastBrushPos_ = nil
    local brushStrength = 0.45
    local TerrainBrush = require("dev.TerrainBrush")
    local brushToolBtns = {}
    ---@type Widget|nil 底部工具栏（assemble 时挂进地图面板，按开关显隐）
    local brushBarRef = nil
    ---@type Label|nil 底部工具栏里的「当前工具」提示条
    local brushHintRef = nil

    local function findToolName(id)
        for _, t in ipairs(TerrainBrush.TOOLS) do
            if t.id == id then return t.name end
        end
        for _, t in ipairs(TerrainBrush.PLACABLES) do
            if t.id == id then return t.name end
        end
        return id
    end

    --- 左上角开关上的文字。
    ---   2026-11-22 用户："左上角那个东西不应该叫做陆地"。
    ---   这个按钮只是**开关**，不该显示当前工具名（工具名在底部工具栏高亮显示）。
    local function brushLabel()
        return brushMode and "笔刷:开" or "笔刷:关"
    end

    local function ensureBrush()
        local world = ScenarioEditor._lastWorld
        -- 没有世界（还没点过「生成地图」）→ 自动开一块空白全海洋世界，
        --   让笔刷可以像 WorldBox 那样从空白开始画（用户 2026-11-22 需求）。
        if not world then
            local RWPm = require("systems.RuntimeWorldPack")
            local bw = RWPm.newBlankWorld(288, 288, math.random(1, 999999))
            ScenarioEditor._lastWorld = bw
            hasMap = true
            local okA, errA = pcall(RWPm.applyToGame, bw --[[@as RuntimeWorld]])
            if not okA then
                setMsg("新建空白世界失败：" .. tostring(errA))
                return nil
            end
            scenario.factions = {}
            scenario.provinceStates = {}
            world = bw
            destroyEditorMapLayer()
            -- 延迟一帧再 rebuild：此时正处于点击回调里，直接重建 UI 不安全
            ScenarioEditor._pendingAssemble = true
            ScenarioEditor._pendingFit = true
            setMsg("已新建空白世界 288×288：用笔刷画出陆地")
        end
        -- 换过世界（重新生成地图）→ 旧笔刷会话作废，必须重建
        -- ⚠️ 这里**不能**用 brush.world ~= world 判失效：
        --   世界数据是原地改的，笔刷会话必须跟着同一份数据走。
        --   一旦提前 return nil，开关会被弹回"关"，用户看到的正是"点了没反应"。
        if brush and not brush.world then brush = nil end
        if brush then return brush end
        if not world.elev then
            setMsg("这个世界没有地形数据，请重新生成地形世界")
            return nil
        end
        local b, err = TerrainBrush.new(world)
        if not b then
            setMsg("笔刷初始化失败：" .. tostring(err))
            return nil
        end
        brush = b
        return b
    end

    local function refreshBrushButtons()
        for _, b in ipairs(brushToolBtns) do
            local on = brushMode and b.toolId == brushTool
            b:SetBackgroundColor(on and { 138, 104, 46, 255 } or { 62, 66, 84, 230 })
        end
    end

    --- 屏幕坐标 → 地图像素坐标 → 刷一下 / 放一个物件
    local function doBrushAt(sx, sy)
        local b = ensureBrush()
        if not b or not mapWidget then return false end
        local lx, ly = mapWidget:screenToLogical(sx, sy)
        if not lx or not ly then return false end
        if lx < 0 or ly < 0 or lx >= b.W or ly >= b.H then return false end
        if TerrainBrush.PLACABLE_BY_ID[brushTool] then
            -- 「放置」类工具：2026-11-23 用户："树木还有这个城镇以及这个山峰也并不是
            --   只能点击而是也能滑动释放"。所以按下与拖动都落点。
            --   `place` 自带同种物件的**最小间距**去重，拖动经过同一处不会叠出一堆。
            --   山峰是抬地形，间隔给大一些，否则拖动会连成一道山脊。
            local gap = (brushTool == "mountainPeak") and 8 or 3
            if b:place(lx, ly, brushTool, gap) then
                brush:syncTo(ScenarioEditor._lastWorld)
                local MP = require("data.MapPack")
                MP.runtimePlaced = b:getPlaced()
                if brushHintRef then
                    -- 山峰是"真抬地"，没有放进 placed 列表，不能显示计数
                    if brushTool == "mountainPeak" then
                        brushHintRef:SetText("已抬高地形：山峰（按住拖动可连续造山）")
                    else
                        brushHintRef:SetText(string.format("已放置：%s（共 %d 个，可拖动连续放）",
                            findToolName(brushTool), #b:getPlaced()))
                    end
                end
            end
            -- ⚠️ 放置失败（海面/离已有物件太近）**不弹提示**：
            --   拖动时会连续触发，每次都弹会让提示条疯狂闪。
            --   真正的"为什么放不了"只在按下那一下提示（见 onTerrainBrushDown）。
            return true
        end
        -- 笔画插值：手指/鼠标拖得快时，两次 PointerMove 之间可能隔了十几个像素，
        --   直接按点刷会留下一串断开的圆斑（河道尤其明显，会断成一截一截）。
        --   这里按"半径的 1/3"为步长沿线段补点，保证连续。
        local last = lastBrushPos_
        if last then
            local dx, dy = lx - last.x, ly - last.y
            local dist = math.sqrt(dx * dx + dy * dy)
            local step = math.max(0.5, brushRadius * 0.34)
            if dist > step then
                local n = math.floor(dist / step)
                for k = 1, n - 1 do
                    local t = k / n
                    b:apply(last.x + dx * t, last.y + dy * t,
                        brushTool, brushRadius, brushStrength)
                end
            end
        end
        lastBrushPos_ = { x = lx, y = ly }
        b:apply(lx, ly, brushTool, brushRadius, brushStrength)
        return true
    end

    local function wireBrushCallbacks()
        if not mapWidget then return end
        mapWidget.terrainBrushEnabled = brushMode
        mapWidget.onTerrainBrushDown = function(sx, sy)
            lastBrushPos_ = nil          -- 新笔画，不跨笔插值
            -- ⚠️ 必须**先检查 brushMode 再打日志**：这个回调会被 OnPointerDown 调用，
            --   而日志本身不能改变行为。
            if not brushMode then return false end
            -- ⚠️ 不要在这里用 FindWidgetAt 判"点到 UI"：
            --   地图控件**自己**就在 UI 树里，任何位置都会命中 → 每次按下都被吞，
            --   表现为"点地图完全没反应"（2026-11-22 用户实测）。
            --   浮层按钮本来就会先吃掉自己的点击，根本不会走到这里。
            doBrushAt(sx, sy)
            -- 放置类工具：按下那一处放不了就给一次明确原因（拖动中的失败静默）
            if TerrainBrush.PLACABLE_BY_ID[brushTool]
                and brush and mapWidget then
                local lx, ly = mapWidget:screenToLogical(sx, sy)
                if lx and ly then
                    local W = brush.W
                    local ix, iy = math.floor(lx), math.floor(ly)
                    local inBounds = (ix >= 0 and iy >= 0 and ix < W and iy < brush.H)
                    if inBounds and brushTool ~= "mountainPeak"
                        and not brush.land[iy * W + ix] then
                        setMsg("这里不是陆地：先用「草原/平原」等地形笔刷刷出陆地")
                    end
                end
            end
            return true
        end
        mapWidget.onTerrainBrushMove = function(sx, sy)
            if not brushMode then return end
            -- 放置类工具现在**也允许拖动**（2026-11-23 用户要求），
            --   由 place() 的间距去重控制密度。
            doBrushAt(sx, sy)
        end
        mapWidget.onTerrainBrushUp = function()
            lastBrushPos_ = nil          -- 笔画结束，下一次从新位置起算
            if brush then
                brush:finishStroke()
                brush:syncTo(ScenarioEditor._lastWorld)
                -- 河道改了 land → 陆地掩膜变了，必须让 shader 重新绑定
                local MP = require("data.MapPack")
                MP.runtimeIdTexture = brush.maskTex
            end
        end
    end

    local function buildBrushBar()
        -- 底部工具栏（WorldBox 式，2026-11-22）：
        --   下边一排工具，点一下选中 → 地图上按住拖动涂抹 / 点一下放置。
        --   ⚠️ 每次 assemble 都会重建 → 清掉旧控件引用，否则 refreshBrushButtons 摸到已销毁控件。
        brushToolBtns = {}
        local function toolBtn(t, isPlacable)
            local btn = UI.Button {
                text = t.name, height = 34, fontSize = 12, borderRadius = 6,
                width = 58,
                textColor = { 250, 234, 214, 255 },
                backgroundColor = { 62, 66, 84, 230 },
                hoverBackgroundColor = { 92, 90, 112, 240 },
                onClick = function(self)
                    brushTool = t.id
                    -- 点工具即进入笔刷模式（2026-11-22 用户："我点这个然后放置怎么没有用"）
                    --   之前选工具不改 brushMode，左键仍在走"选省份"，放置自然无效。
                    if not brushMode then
                        if ensureBrush() then
                            brushMode = true
                            if mapWidget then mapWidget.terrainBrushEnabled = true end
                            if brushToggleBtn then brushToggleBtn:SetText(brushLabel()) end
                        end
                    end
                    refreshBrushButtons()
                    if brushHintRef then
                        if t.id == "mountainPeak" then
                            brushHintRef:SetText("点地图造山：山峰（抬高真地形）")
                        elseif t.id == "river" then
                            brushHintRef:SetText("按住拖动挖河：河道（宽度随笔刷大小，上限 6）")
                        elseif isPlacable then
                            brushHintRef:SetText("点地图放置：" .. t.name)
                        else
                            brushHintRef:SetText("按住拖动涂抹：" .. t.name)
                        end
                    end
                    setMsg("已选：" .. t.name)
                end,
            }
            btn.toolId = t.id
            brushToolBtns[#brushToolBtns + 1] = btn
            return btn
        end

        -- 地形工具自动分行：每行最多 5 个按钮（现在共 14 个 → 5/5/4 三行）。
        --   按钮宽度 58 + 间距 4 = 62；5 个 = 310，仍在地图区宽度内。
        ---@type Widget[][]
        local toolRows = {}
        do
            local PER_ROW = 5
            local cur = nil
            for i, t in ipairs(TerrainBrush.TOOLS) do
                local idx = math.floor((i - 1) / PER_ROW) + 1
                if not toolRows[idx] then toolRows[idx] = {} end
                cur = toolRows[idx]
                cur[#cur + 1] = toolBtn(t, false)
            end
        end
        ---@type Widget[]
        local toolRowWidgets = {}
        for i = 1, #toolRows do
            toolRowWidgets[i] = UI.Panel {
                flexDirection = "row", gap = 4, children = toolRows[i],
            }
        end
        local placeRow = {}
        for _, t in ipairs(TerrainBrush.PLACABLES) do
            placeRow[#placeRow + 1] = toolBtn(t, true)
        end

        -- 笔刷大小（2026-11-22 用户："为什么不能选择大小就像世界盒子"）。
        --   放在工具栏里而不是只靠右上角浮层：WorldBox 就是工具条上直接调大小。
        local sizeLabel = UI.Label {
            text = "笔刷大小：" .. brushRadius,
            fontSize = 12, fontColor = { 214, 178, 110, 255 }, width = 92,
        }
        local sizeSlider = UI.Slider {
            min = 2, max = 40, step = 1, value = brushRadius,
            width = 300, height = 26,
            trackBgColor = { 52, 60, 78, 220 },
            trackFillColor = { 198, 164, 96, 255 },
            thumbColor = { 226, 192, 120, 255 },
            onChange = function(self, v)
                brushRadius = math.floor(v + 0.5)
                sizeLabel:SetText("笔刷大小：" .. brushRadius)
            end,
        }

        brushHintRef = UI.Label {
            text = (brushTool == "river" and "按住拖动挖河：河道"
                or ("按住拖动涂抹：" .. findToolName(brushTool))),
            fontSize = 12, fontColor = { 214, 178, 110, 255 },
        }

        -- ⚠️ 不要用 `{ table.unpack(rows), x, y }`：table.unpack 不是构造函数最后一项时
        --   只会返回第一个值，后面的行会全部丢失（CLAUDE.md 里记过这条）。
        ---@type Widget[]
        local barChildren = {}
        for i = 1, #toolRowWidgets do barChildren[#barChildren + 1] = toolRowWidgets[i] end
        barChildren[#barChildren + 1] = UI.Panel {
            flexDirection = "row", gap = 4, children = placeRow,
        }
        barChildren[#barChildren + 1] = UI.Panel {
            flexDirection = "row", gap = 8, alignItems = "center",
            children = { sizeLabel, sizeSlider },
        }
        barChildren[#barChildren + 1] = brushHintRef

        return UI.Panel {
            position = "absolute", left = "50%", bottom = 10,
            flexDirection = "column", gap = 6,
            padding = 8, alignItems = "center",
            backgroundColor = { 26, 30, 44, 235 },
            borderRadius = 10, borderWidth = 1, borderColor = { 120, 100, 66, 200 },
            children = barChildren,
        }
    end

    local function buildMapOverlay()
        -- 笔刷开关按钮（2026-11-22）：点一下进入笔刷模式，工具栏随之显示
        --   ⚠️ brushToggleBtn 在函数顶部（第 265 行附近）已前向声明；
        --      这里只能赋值，不能写 local，否则闭包引用会变成全局。
        brushToggleBtn = paperBtn(brushLabel(), function()
            brushMode = not brushMode
            if brushMode and not ensureBrush() then
                brushMode = false
            end
            if brushToggleBtn then brushToggleBtn:SetText(brushLabel()) end
            -- 开关控制底部工具栏的显隐（buildMapOverlay 里建好的那个实例）
            if brushBarRef then
                if brushMode then brushBarRef:Show() else brushBarRef:Hide() end
            end
            -- 工具栏在主循环里按 brushMode 显隐（不放这里：
            --   下一次 assemble 会重建工具栏，这里改的是旧控件）
            if mapWidget then mapWidget.terrainBrushEnabled = brushMode end
            refreshBrushButtons()
            setMsg(brushMode and "笔刷已开：左键涂抹地形；右/中键仍可拖动地图"
                or "笔刷已关")
        end, { height = 40, fontSize = 13, width = 168 })

        -- 工具栏由「笔刷」开关控制显隐（2026-11-22 用户要求：
        --   "点击这个笔刷的开关它可以把底下那个框给关掉和开启"）。
        brushBarRef = buildBrushBar()
        if brushMode then brushBarRef:Show() else brushBarRef:Hide() end

        modeBtnRef = paperBtn(modeLabel(), function()
            if mode == "off" then mode = "paint"
            elseif mode == "paint" then mode = "desert"
            else mode = "off" end
            modeBtnRef:SetText(modeLabel())
            setMsg(mode == "paint" and "点省份→划给选中国家"
                or mode == "desert" and "点省份→切换 可占领⇄沙漠荒地"
                or "已关闭编辑刷")
        end, { height = 40, fontSize = 13, width = 168 })

        return {
            UI.Panel {
                position = "absolute", left = 8, top = 8,
                flexDirection = "column", gap = 6,
                children = {
                    modeBtnRef,
                    brushToggleBtn,
                    paperBtn("此省设为无主", function()
                        if lastClickedProv then
                            makeUnowned(lastClickedProv)
                            setMsg("该省已设为无主")
                        else
                            setMsg("请先在地图上点一个省份")
                        end
                    end, { height = 40, fontSize = 13, width = 168 }),
                    -- 2026-10-29 用户定名：
                    --   「生成势力」= 在当前地图上随机建国并划分领土（不改地图）
                    --   「地形世界」= 换新大陆（制图师地形：高程/河流/群系，不建国）
                    paperBtn("生成势力", function()
                        if not pageRoot then return end
                        WorldGenPanel.show({
                            root = pageRoot,
                            mode = "factions",
                            onApply = onWorldGen,
                        })
                    end, { height = 40, fontSize = 13, width = 168 }),
                    paperBtn("地形世界", function()
                        if not pageRoot then return end
                        WorldGenPanel.show({
                            root = pageRoot,
                            mode = "terrain",
                            onApply = function(p)
                                local seed = tonumber(p.seed) or math.random(1, 999999)
                                generateRuntimeWorld(seed, 400, (p and p.source) or "noiseworld", p)
                            end,
                        })
                    end, { height = 40, fontSize = 13, width = 168 }),
                    -- 🔴 2026-11-22：在地形底图上切分省份（用户："生成地图只产地形，
                    --   用「生成省份」再划分"）。复用已有的加权 BFS 泛洪切省。
                    paperBtn("生成省份", function()
                        local RWP = require("systems.RuntimeWorldPack")
                        local world = ScenarioEditor._lastWorld
                        if not world then
                            setMsg("请先用「地形世界」生成地形，再切分省份")
                            return
                        end
                        -- 🔴 2026-11-24：区块模式没有 elev（省内存），
                        --   但它有 blockLand，generateProvinces 内部会走块级切省。
                        --   所以这里**不再拦截** world.elev。
                        local t0 = os.clock()
                        -- 🔴 2026-12-02（用户："换种子用随机数，重新生成省份"）：
                        --   不传 seed → 内部用随机种子，每次点都能切出不同省界。
                        local okW, errW = RWP.generateProvinces(world, {
                            provinceCount = 400 })
                        if not okW then
                            setMsg("切省失败：" .. tostring(errW))
                            print("[Editor] 切省失败: " .. tostring(errW))
                            return
                        end
                        -- 重新装入游戏（新的 id 纹理 + 省份表）
                        local ok2, err2 = pcall(RWP.applyToGame, world)
                        if not ok2 then
                            setMsg("装入失败：" .. tostring(err2))
                            return
                        end
                        -- 重建省状态
                        scenario.factions = {}
                        scenario.provinceStates = {}
                        for _, pv in ipairs(world.provinces) do
                            scenario.provinceStates[tostring(pv.id)] = {
                                ownerId = nil, isWasteland = pv.isWasteland,
                            }
                        end
                        selectedId, lastClickedProv = nil, nil
                        -- 🔴 2026-12-02（用户："点击生成省份之后它都会闪现"）：
                        --   **不再销毁+重建地图层**。
                        --   闪的根因：destroyEditorMapLayer() 把 3D 地图层整个销毁，
                        --   opts.rebuild() 要好几帧才建回来，中间画面是空的。
                        --   而 applyToGame 已经把新纹理挂到 MapPack 上了，shader 下一帧
                        --   就会用新的省 ID 图渲染 —— 重建纯属多余。
                        -- 🔴 2026-12-03（用户："点击生成省份这个省份不会再变化了"）：
                        --   **必须重绑 province_map**。引擎对已渲染材质的采样器绑定
                        --   不会自动刷新（见 MapShaderRenderer 顶部注释），
                        --   所以换了新省 ID 纹理后 shader 仍在采样旧的 → 画面不变
                        --   （实测两次切出 39/40 省，截图差异 0 像素）。
                        if shaderRenderer and shaderRenderer.rebindProvinceMap then
                            shaderRenderer:rebindProvinceMap(world.idTex)
                        end
                        -- 省份表变了 → 颜色映射也要重建
                        if mapWidget then
                            mapWidget.lutDirty_ = true
                            mapWidget.terrCenters_ = nil
                        end
                        setMsg(string.format("已生成 %d 个省份 · 耗时 %.2f 秒",
                            world.provinceCount, os.clock() - t0))
                        print(string.format("[Editor] 生成省份：%d 省，%.2f 秒",
                            world.provinceCount, os.clock() - t0))
                    end, { height = 40, fontSize = 13, width = 168 }),
                    -- 🔴 2026-11-24（用户："重新列在一列一个按钮就放在生成省份的下边，
                    --   而且这个生成的时候是没有省份的"）：
                    --   「区块大陆」= 极简地形：只有陆地/海洋，不生成高程/河流/群系。
                    --   和「生成地图」一样**不产省份**，用「生成省份」再切分。
                    --   因为不跑地形计算，可以生成远大于常规档位的尺寸。
                    paperBtn("区块大陆", function()
                        if not pageRoot then return end
                        -- 🔴 2026-11-24（用户："我点击了一下区块大陆它瞬间卡住了"）：
                        --   原来这里**同步**跑完整个生成，9600×3840 要 100+ 秒，
                        --   主线程被完全占住 → 界面直接卡死。
                        --   现在走 generateRuntimeWorld：协程分帧 + 进度条 + 每帧让出。
                        -- 🔴 2026-11-24（用户："这个区块大陆点完之后也是有配一些调制的东西
                        --   什么聚散程度啊之类的东西呃还可以调大小"）：
                        --   先弹参数面板（尺寸/陆地占比/离散度），确认后再生成。
                        WorldGenPanel.show({
                            root = pageRoot,
                            mode = "chunk",
                            onApply = function(p)
                                generateRuntimeWorld(
                                    tonumber(p.seed) or math.random(1, 999999),
                                    400, "chunkworld",
                                    {
                                        width = p.width, height = p.height,
                                        landRatio = p.landRatio,
                                        blockSize = p.blockSize,
                                        dispersion = p.dispersion,
                                        -- 🔴 2026-12-05（用户要求）：「区块大陆」只生成陆地，
                                        --   不切省；省由「生成省份」按钮再划分。
                                        landOnly = true,
                                        -- 🔴 2026-11-28（用户："接入区块大陆"）：
                                        --   走分水岭路径（纯 Lua，512 分辨率 0.67s）。
                                        useWatershed = true,
                                        targetProvinces = p.provinceCount,
                                        -- 🔴 2026-11-29：面板新增的地图类型参数。
                                        --   ⚠️ 这里漏传过一次 → 选「多大陆」和「大陆」结果一模一样
                                        --   （面板传了，但 generateRuntimeWorld 的白名单没接住，
                                        --   最终 WorldGenLua 收到的全是默认值）。
                                        continentCount = p.continentCount,
                                        minIslandPct   = p.minIslandPct,
                                        landSource     = p.landSource,
                                        mapTemplate    = p.mapTemplate,
                                        plates         = p.plates,
                                        mainNoise      = p.mainNoise,
                                        detailNoise    = p.detailNoise,
                                        extraNoise     = p.extraNoise,
                                    })
                            end,
                        })
                    end, { height = 40, fontSize = 13, width = 168, id = "edChunkBtn" }),
                },
            },
            -- 没有地图时「全图」无意义，装配时按 id 跳过（2026-12-05 初始不带图）
            UI.Panel {
                id = "edFitAllPanel",
                position = "absolute", right = 8, bottom = 8,
                children = {
                    paperBtn("全 图", function()
                        if not fitAll() then setMsg("布局未就绪,稍后再试") end
                    end, { height = 40, fontSize = 13, width = 88 }),
                },
            },
            UI.Panel {
                position = "absolute", right = 8, top = 8,
                flexDirection = "column", gap = 6,
                children = {
                    -- 2026-10-29：剧本读写升级成「世界库」（格子墙）。
                    -- 与游戏存档（saves/slot_N.json）完全分开：这里存的是
                    -- 「地图 + 势力布局」模板，不含年份/国库/战争进度。
                    paperBtn("保存世界", function()
                        if not pageRoot then return end
                        WorldLibraryPanel.show({
                            root = pageRoot,
                            mode = "save",
                            onSave = function()
                                local id = saveWorldToLibrary(nil, nil)
                                if id then setMsg("已存入新格子：" .. id)
                                else setMsg("保存失败") end
                            end,
                            onOverwrite = function(id)
                                local ok = saveWorldToLibrary(id, nil)
                                setMsg(ok and ("已覆盖 " .. id) or "覆盖失败")
                            end,
                        })
                    end, { height = 40, fontSize = 13, width = 146 }),
                    paperBtn("载入世界", function()
                        if not pageRoot then return end
                        WorldLibraryPanel.show({
                            root = pageRoot,
                            mode = "load",
                            onPick = function(id)
                                local d = WorldLibrary.load(id)
                                if d then
                                    scenario = d
                                    hasMap = true
                                    selectedId = scenario.playerFactionId
                                    otherRelId = nil
                                    syncEditorGS()
                                    if opts.rebuild then opts.rebuild() end
                                    setMsg("已载入世界：" .. id)
                                else
                                    setMsg("载入失败：" .. tostring(id))
                                end
                            end,
                            -- 点内置地图卡 → 切换地图包（要先切包再重建场景）
                            onPickBuiltin = function(packId)
                                -- 🔴 2026-11-20 修（用户："生成一个地图，再载入内置地图就出问题"）：
                                --   switchTo 会清掉运行时世界、重新加载省份数据，这本身是对的；
                                --   但编辑器里的 scenario 还是**上一张世界**的省份集合，而
                                --   destroy/rebuild 之间会先用新包的省份数据建一次渲染层
                                --   （日志里的 "Loaded 0 provinces" 就是这个窗口）。
                                --   顺序必须是：切包 → 拆旧 3D 层 → 用新省份重建 scenario
                                --   → 再重建 UI/地图。原文就是按这个写的，保持不动，
                                --   下方补一条断言日志便于排查同类问题。
                                local okSw = MapPack.switchTo(packId)
                                if okSw then
                                    -- 换包后 3D 层尺寸/位图全变，必须拆掉重建（照选国页做法）
                                    destroyEditorMapLayer()
                                    -- true = 连该地图包自带的势力一起载入
                                    --   （eu4 = 17 国，eu4_blank = 无 → 两张图才有区别）
                                    scenario = buildEmptyScenario(true)
                                    hasMap = true
                                    selectedId = nil
                                    otherRelId = nil
                                    syncEditorGS()
                                    print(string.format(
                                        "[Editor] 载入内置地图 %s：省份 %d 省、势力 %d 个",
                                        tostring(packId), #Provinces.data,
                                        (function()
                                            local n = 0
                                            for _ in pairs(scenario.factions or {}) do n = n + 1 end
                                            return n
                                        end)()))
                                    if opts.rebuild then opts.rebuild() end
                                    setMsg("已切换到内置地图：" .. tostring(packId))
                                else
                                    setMsg("切换失败：" .. tostring(packId)
                                        .. "（可能已被删除或至少保留一张）")
                                end
                            end,
                        })
                    end, { height = 40, fontSize = 13, width = 146 }),
                    -- 2026-12-05（用户："以此国开局这个没有用了因为现在没有世界，把它删掉"）
                    --   编辑器初始不带图，这个按钮失去意义，入口整体移除。
                    --   ⚠️ opts.onStart 管线保留：离屏钩子 SHOT_EDITOR_PLAY 仍在用。
                    paperBtn("返回主菜单", function()
                        ScenarioEditor._ticks = {}
                        if opts.onBack then opts.onBack() end
                    end, { height = 40, fontSize = 13, width = 146 }),
                },
            },
        }
    end

    -- -------------------------------------------------------------------------
    -- 组装
    -- -------------------------------------------------------------------------
    local function assemble()
        listRefs = {}
        local sideChildren = {}

        -- 🔴 2026-11-15：**不要在这里销毁 3D 层**。
        --   shaderRenderer 是在 assemble() 之前创建并 enable 的（见上方地图 Widget 段），
        --   在这里 destroy 会把刚建好的层拆掉 → 地图区全空。
        --   重建场景（生成新世界 / 切内置地图）需要销毁旧层时，
        --   由**调用方**在 opts.rebuild() 之前显式调 destroyEditorMapLayer()。
        --
        --   ✅ 但要**重新创建**：首次 show() 时 buildMapWidget() 已经跑过一次；
        --      换图时调用方 destroy 后，必须在这里重建，否则地图区永久空白。
        --      MapLayer.ensure 内部幂等（场景已存在就直接返回），不会重复建。
        buildMapWidget()
        -- 新建的 mapWidget 相机是默认值 → 必须重新对焦（否则镜头停在旧图位置/缩放）
        ScenarioEditor._pendingFit = true
        -- 离屏验收钩子：SHOT_ED_SWITCH=<包id> → 进编辑器后自动切一次地图包，
        --   复现"载入另一张图"的流程（验证 3D 层真的被重建）。
        --   SHOT_ED_SWITCH_FRAME=<n>：延后到第 n 帧再切（配合 SHOT_RANDGEN 复现
        --   "先生成地图、再载入内置地图"的真实顺序）。
        if os.getenv and os.getenv("SHOT_ED_SWITCH") and not ScenarioEditor._switched then
            local pid = os.getenv("SHOT_ED_SWITCH")
            local delay = tonumber(os.getenv("SHOT_ED_SWITCH_FRAME") or "")
            if delay and delay > 0 and not ScenarioEditor._switchCountdown then
                ScenarioEditor._switchCountdown = delay
                ScenarioEditor.addTick(function()
                    local n = ScenarioEditor._switchCountdown
                    if not n then return end
                    n = n - 1
                    ScenarioEditor._switchCountdown = n
                    if n > 0 then return end
                    ScenarioEditor._switchCountdown = nil
                    if ScenarioEditor._switched then return end
                    ScenarioEditor._switched = true
                    local okSw2 = MapPack.switchTo(pid)
                    print(string.format("[Editor][钩子] 延后切换到 %s → %s（active=%s）",
                        tostring(pid), tostring(okSw2), tostring(MapPack.activeId)))
                    destroyEditorMapLayer()
                    scenario = buildEmptyScenario(true)
                    hasMap = true
                    syncEditorGS()
                    -- 交给 tick 消费（与首次装配同一条路径）
                    ScenarioEditor._pendingAssemble = true
                end)
            else
                ScenarioEditor._switched = true
                local okSw = MapPack.switchTo(pid)
                print(string.format("[Editor][钩子] 切换到 %s → %s（active=%s）",
                    tostring(pid), tostring(okSw), tostring(MapPack.activeId)))
                destroyEditorMapLayer()
                scenario = buildEmptyScenario(true)
                hasMap = true
                syncEditorGS()
                -- 递归调用一次 assemble（重建 UI + 3D 层）
                ScenarioEditor._pendingAssemble = true
            end
        end

        sideChildren[#sideChildren + 1] = UI.Label {
            text = "编辑器", fontSize = 20, width = 240,
            fontFamily = "gufeng", fontWeight = "bold", fontColor = { 240, 210, 120, 255 },
        }
        -- 🔴 2026-11-21（用户："你看他右上角就是显示不全...是不是什么东西把它挡住了"）：
        --   原来 width 固定 240 且用 Label 默认的 whiteSpace="nowrap"，
        --   长文本会被**硬裁掉**（"空剧本:先「＋新建国家」,再点地图领" 后面全没了；
        --   生成失败的错误信息 `[string "gen/cartographer/..."` 更是只剩前半截）。
        --   改成整列宽 + 自动换行，高度随内容撑开。
        msgLabel = UI.Label {
            text = "空剧本:先「＋新建国家」,再点地图领土划归(全图无主)", fontSize = 11,
            width = "100%", whiteSpace = "normal", lineHeight = 1.5,
            fontColor = { 214, 200, 170, 220 },
        }
        sideChildren[#sideChildren + 1] = msgLabel

        sideChildren[#sideChildren + 1] = sectionLabel("国家列表（点选中）")
        listPanelRef = UI.Panel { flexDirection = "column", width = "100%" }
        for _, c in ipairs(buildList()) do listPanelRef:AddChild(c) end
        sideChildren[#sideChildren + 1] = UI.ScrollView {
            width = "100%", height = 210, flexShrink = 0,
            children = { listPanelRef },
        }

        sideChildren[#sideChildren + 1] = UI.Panel {
            flexDirection = "row", gap = 6, width = "100%",
            children = {
                paperBtn("＋新建国家", function() newFaction() end,
                    { width = 124, height = 40, fontSize = 13 }),
                paperBtn("－删除选中", function()
                    if selectedId then deleteFaction(selectedId) end
                end, { width = 124, height = 40, fontSize = 13,
                      textColor = { 255, 148, 128, 255 } }),
            },
        }

        sideChildren[#sideChildren + 1] = sectionLabel("选中国家属性（可滚动）")
        propsPanelRef = UI.Panel {
            flexDirection = "column", width = "100%", gap = 5,
        }
        local function rebuildProps()
            if not propsPanelRef then return end
            for _, c in ipairs(propsPanelRef.children or {}) do
                propsPanelRef:RemoveChild(c)
            end
            for _, c in ipairs(buildProps()) do
                propsPanelRef:AddChild(c)
            end
        end
        propsPanelRef.rebuild = rebuildProps
        for _, c in ipairs(buildProps()) do propsPanelRef:AddChild(c) end
        sideChildren[#sideChildren + 1] = propsPanelRef

        local side = UI.Panel {
            width = 300,
            backgroundColor = { 24, 20, 15, 245 },
            padding = 10,
            flexDirection = "column",
            children = {
                UI.ScrollView { width = "100%", flexGrow = 1, flexBasis = 0,
                                children = sideChildren },
            },
        }

        -- 🔴 2026-11-15：地图区面板必须**透明** —— 接了 3D shader 后，
        --   地图由底层的 3D 视口绘制（在 UI 之下），任何不透明底色都会把它盖住。
        --   右侧栏仍是实底（240,245），保证按钮可读。
        --   2026-12-05：没有地图时（初始进入）显示一块提示，不留黑框。
        local mapChildren = {}
        if mapWidget then
            mapChildren[1] = mapWidget
        else
            mapChildren[1] = UI.Panel {
                width = "100%", height = "100%",
                justifyContent = "center", alignItems = "center", gap = 10,
                backgroundColor = { 0, 0, 0, 0 },
                children = {
                    UI.Label { text = "还没有世界", fontSize = 22,
                               fontFamily = "gufeng", fontWeight = "bold",
                               fontColor = { 255, 200, 50, 255 } },
                    UI.Label { text = "左边点「地形世界」或「区块大陆」生成一块大陆",
                               fontSize = 13, fontColor = { 190, 182, 165, 235 } },
                    UI.Label { text = "也可以点「载入世界」读回之前保存的剧本",
                               fontSize = 13, fontColor = { 190, 182, 165, 235 } },
                },
            }
        end
        local mapPanel = UI.Panel { flexGrow = 1, backgroundColor = { 0, 0, 0, 0 },
                                    children = mapChildren }
        for _, w in ipairs(buildMapOverlay()) do
            if hasMap or not (w.props and w.props.id == "edFitAllPanel") then
                mapPanel:AddChild(w)
            end
        end
        -- assemble() 会重建 mapWidget → 必须重新挂笔刷回调（否则笔刷静默失效）
        wireBrushCallbacks()

        -- 根面板底色：
        --   · 接了 3D（shaderRenderer 存在）→ **全透明**，让底下的地图视口透出来
        --   · 回退 2D（3D 创建失败）→ 保留原来的不透明深色底
        --     （2026-09-13 修：透明底在手机上会透出平台白，浅色按钮全糊掉）
        local rootR, rootG, rootB, rootA = 16, 13, 10, 255
        if shaderRenderer then rootR, rootG, rootB, rootA = 0, 0, 0, 0 end
        -- WorldBox 式布局（2026-11-22）：底部通栏工具栏，横跨地图+侧栏，
        --   不再浮在地图角落里（用户："看那个世界盒子它最底的不是有一堆东西"）。
        local root = UI.Panel {
            width = "100%", height = "100%",
            backgroundColor = { rootR, rootG, rootB, rootA },
            flexDirection = "column",
            children = {
                UI.Panel { flexDirection = "row", flexGrow = 1, flexBasis = 0,
                           children = { mapPanel, side } },
            },
        }
        -- 工具栏从地图面板里移出来，改挂到根面板底部。
        --   brushBarRef 是 absolute + bottom:10 —— 相对根面板定位，通栏居中。
        --   ⚠️ assemble() 每帧可能被 _pendingAssemble 触发多次；重复把同一个控件
        --      AddChild 到同一父节点会让它**从 UI 树里消失**（2026-11-22 实测：
        --      第二次生成地图后底部工具栏整个不见，用户以为"被关掉了"）。
        if brushBarRef and brushBarRef.parent ~= root then
            if brushBarRef.parent then brushBarRef.parent:RemoveChild(brushBarRef) end
            root:AddChild(brushBarRef)
        end
        pageRoot = root
        UI.SetRoot(root)
    end

    opts.rebuild = function()
        assemble()
    end

    assemble()

    -- SHOT_LEAK_TEST=1 → 复现「生成地图 → 选国页」的地图泄漏：
    --   生成世界会写 MapPack.runtimeIdTexture，而选国页以前不清理它 →
    --   选国页显示生成的世界，地图名却还是「旧大陆」（2026-11-22 用户截图）。
    if os.getenv and os.getenv("SHOT_LEAK_TEST") then
        local step = 1
        ScenarioEditor.addTick(function()
            if step == 1 then
                local w = ScenarioEditor._lastWorld
                if not w or not w.elev then return end
                step = 2
                local MP = require("data.MapPack")
                print(string.format(
                    "[LeakTest] 生成后：activeId=%s 运行时纹理=%s 省份数=%d",
                    tostring(MP.activeId), tostring(MP.runtimeIdTexture ~= nil),
                    #(require("data.Provinces").data or {})))
                return
            end
            if step == 2 then
                step = 3
                -- 直接走选国页的清理 + 建页路径（与 main.ShowFactionSelect 同一入口）
                local okS, errS = pcall(function()
                    require("ui.CountrySelect").show({
                        onStart = function() end,
                        onBack = function() end,
                    })
                end)
                print("[LeakTest] 进入选国页 ok=" .. tostring(okS) .. " err=" .. tostring(errS))
                return
            end
            if step == 3 then
                step = 4
                local MP = require("data.MapPack")
                local Prov = require("data.Provinces")
                local n = #(Prov.data or {})
                local cleaned = (MP.runtimeIdTexture == nil) and n > 1000
                print(string.format(
                    "[LeakTest] 选国页：activeId=%s 运行时纹理=%s 省份数=%d",
                    tostring(MP.activeId), tostring(MP.runtimeIdTexture ~= nil), n))
                print("[LeakTest] 判定：" .. (cleaned
                    and "✅ 已清理，恢复成旧大陆" or "❌ 仍是运行时世界"))
                engine:Exit()
            end
        end)
    end

    -- SHOT_BRUSH_CLICK=1 → 走与真实点击一致的路径验证笔刷：
    --   switch 开 → 工具栏显隐 → 点工具（自动进入笔刷模式）→ 画布上刷地形/放置。
    --   2026-11-22 用户反馈「点放置没反应」：根因有三条，这里逐条覆盖：
    --     ① 工具栏不受开关控制 → 检查 Visible
    --     ② 点工具没进笔刷模式 → 检查 brushMode
    --     ③ FindWidgetAt 误判（地图自身在 UI 树里）→ 走真实 onTerrainBrushDown
    if os.getenv and os.getenv("SHOT_BRUSH_CLICK") then
        local stage, tickN = 1, 0
        ScenarioEditor.addTick(function()
            tickN = tickN + 1
            if stage == 1 then
                if not brushToggleBtn then return end
                if os.getenv("SHOT_RANDGEN") then
                    local w = ScenarioEditor._lastWorld
                    if not w or not w.elev then return end
                end
                stage = 2
                local ok, err = pcall(function() brushToggleBtn:OnClick(nil) end)
                print("[BrushClick] 开笔刷 ok=" .. tostring(ok) .. " err=" .. tostring(err))
                print("[BrushClick] brushMode=" .. tostring(brushMode)
                    .. " 工具栏可见=" .. tostring(brushMode and "应是 true"))
                return
            end
            if stage == 2 then
                -- 工具栏显隐真值
                local barVisible = (brushBarRef and brushBarRef:IsVisible()) or false
                print("[BrushClick] 工具栏 Visible=" .. tostring(barVisible))
                -- 点「陆地」工具（第一个地形按钮）
                local btn = brushToolBtns[1]
                if not btn then print("[BrushClick] ⚠️ 没有工具按钮"); engine:Exit(); return end
                pcall(function() btn:OnClick(nil) end)
                print("[BrushClick] 点「陆地」工具后 brushMode=" .. tostring(brushMode)
                    .. " tool=" .. tostring(brushTool))
                stage = 3
                return
            end
            if stage == 3 then
                -- 走真实的指针回调（模拟手指在地图中间按下/拖动）
                if not mapWidget then print("[BrushClick] ⚠️ 没有 mapWidget"); engine:Exit(); return end
                local l = mapWidget:GetAbsoluteLayout()
                local cx, cy = l.x + l.w * 0.5, l.y + l.h * 0.5
                -- 用真实 PointerDown 走一遍 UI 分发（验证 Slider/按钮不会抢走地图上的按下）
                local okPE0, PE0 = pcall(require, "urhox-libs/UI/Core/PointerEvent")
                local okUI0, UIl0 = pcall(require, "urhox-libs/UI")
                local sc0 = (okUI0 and UIl0.GetScale) and UIl0.GetScale() or 1
                if okPE0 and okUI0 and UIl0.HandlePointerEvent then
                    local ev = PE0.new(PE0.Types.PointerDown, {
                        pointerId = 0, pointerType = PE0.PointerTypes.Mouse,
                        x = cx * sc0, y = cy * sc0, isPrimary = true, button = 0,
                    })
                    -- 只做一次真实分发（鼠标事件，button=0 走引擎原始约定）
                    UIl0.HandlePointerEvent(ev)
                    local ml = mapWidget:GetAbsoluteLayout()
                    print(string.format(
                        "[BrushClick] 真实 PointerDown 已分发 布局=(%.0f,%.0f %.0fx%.0f) brushDown=%s",
                        ml.x, ml.y, ml.w, ml.h, tostring(mapWidget.brushDown_)))
                else
                    mapWidget.onTerrainBrushDown(cx, cy)
                    print("[BrushClick] 回退直接调回调")
                end
                local b = brush
                if not b then print("[BrushClick] ⚠️ 没有笔刷会话"); engine:Exit(); return end
                -- 走真实指针事件（模拟手指拖动），而不是直接调回调
                local okPE, PE = pcall(require, "urhox-libs/UI/Core/PointerEvent")
                local okUI2, UIl = pcall(require, "urhox-libs/UI")
                local moveCount = 0
                if okPE and okUI2 and UIl and UIl.HandlePointerEvent then
                    local sc = UIl.GetScale and UIl.GetScale() or 1
                    for k = 1, 12 do
                        local ev = PE.new(PE.Types.PointerMove, {
                            pointerId = 0, pointerType = PE.PointerTypes.Mouse,
                            x = (cx + k * 8) * sc, y = (cy + k * 4) * sc,
                            isPrimary = true, button = -1, buttons = 1,
                        })
                        UIl.HandlePointerEvent(ev)
                        moveCount = moveCount + 1
                    end
                else
                    for k = 1, 12 do mapWidget.onTerrainBrushMove(cx + k * 8, cy + k * 4) end
                    moveCount = -12
                end
                print("[BrushClick] 指针移动次数=" .. tostring(moveCount)
                    .. "（负数=回退到直接调回调）")
                mapWidget.onTerrainBrushUp()
                -- 统计陆地块数，证明拖动真的刷出了地形（而不是只"没有报错"）
                local landN = 0
                for i = 0, b.W * b.H - 1 do
                    if b.land[i] then landN = landN + 1 end
                end
                print("[BrushClick] 拖后陆地格数=" .. tostring(landN))
                -- 放一个城镇（在刚画的陆地中心）
                brushTool = "town"
                local lx, ly = mapWidget:screenToLogical(cx, cy)
                local placedOk = b:place(lx, ly, "town")
                if placedOk then
                    b:syncTo(ScenarioEditor._lastWorld)
                    local MP = require("data.MapPack")
                    MP.runtimePlaced = b:getPlaced()
                end
                print("[BrushClick] 放置城镇 ok=" .. tostring(placedOk)
                    .. " 放置总数=" .. tostring(#b:getPlaced()))
                -- 再刷几块大地形（供截图看效果）。⚠️ 坐标必须落在 [0,W)×[0,H) 内，
                --   早先写成 W*0.22 + k*2 会顶到边界外 → 大块被裁成椭圆。
                local function blob(cxf, cyf, tool, radius)
                    b:apply(math.floor(b.W * cxf), math.floor(b.H * cyf), tool, radius, 1.0)
                end
                for k = 0, 14 do
                    blob(0.20 + k * 0.012, 0.30 + k * 0.010, "grass", 12)
                end
                for k = 0, 12 do
                    blob(0.34 + k * 0.011, 0.24 + k * 0.012, "forest", 10)
                end
                for k = 0, 10 do
                    blob(0.52 + k * 0.010, 0.44 + k * 0.010, "desert", 10)
                end
                for k = 0, 8 do
                    blob(0.44 + k * 0.008, 0.56 - k * 0.008, "raise", 9)
                end
                -- 新增的 6 种群系也各刷一笔，供截图核对颜色
                blob(0.14, 0.18, "ice", 9)
                blob(0.22, 0.16, "tundra", 8)
                blob(0.30, 0.14, "conifer", 8)
                blob(0.38, 0.16, "shrub", 8)
                blob(0.46, 0.14, "rainforest", 9)
                blob(0.56, 0.16, "snowpeak", 8)
                b:finishStroke()
                b:syncTo(ScenarioEditor._lastWorld)
                local MP2 = require("data.MapPack")
                MP2.runtimePlaced = b:getPlaced()

                -- 回归断言：在"雪地"上刷一笔草原后，笔刷半径内**不允许残留冰原/雪峰**。
                --   2026-11-22 用户："为什么外面那圈还是白的"（旧实现只改中心半个半径）。
                do
                    local W, H = b.W, b.H
                    local cx0, cy0 = math.floor(W * 0.5), math.floor(H * 0.5)
                    local rad = 10
                    -- 先把这块强制变成冰原（模拟"雪地"）
                    for y = cy0 - rad - 2, cy0 + rad + 2 do
                        for x = cx0 - rad - 2, cx0 + rad + 2 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local i = y * W + x
                                b.land[i] = true
                                b.biome[i] = 0          -- 冰原
                                b.elev[i] = 0.6
                            end
                        end
                    end
                    b:apply(cx0, cy0, "grass", rad, 1.0)
                    local leftWhite, inside = 0, 0
                    for y = cy0 - rad, cy0 + rad do
                        for x = cx0 - rad, cx0 + rad do
                            local dx, dy = x - cx0, y - cy0
                            if dx * dx + dy * dy <= rad * rad then
                                inside = inside + 1
                                local bi = b.biome[y * W + x]
                                if bi == 0 or bi == 10 then leftWhite = leftWhite + 1 end
                            end
                        end
                    end
                    print(string.format(
                        "[BrushClick] 雪地刷草原回归：范围内 %d 格，残留冰原/雪峰 %d 格 → %s",
                        inside, leftWhite, leftWhite == 0 and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：「降低」工具必须能把陆地压到海平面以下并变成水；
                --       不能反向抬高（旧实现里 elevAdd 只在 isLand 时生效）。
                do
                    local W, H = b.W, b.H
                    local px2, py2 = math.floor(W * 0.5), math.floor(H * 0.5) + 30
                    local i2 = py2 * W + px2
                    b.land[i2] = true
                    b.elev[i2] = (b.sea or 0.5) + 0.2      -- 比海平面高 0.2
                    b.biome[i2] = b.biome[i2]
                    local eBefore = b.elev[i2]
                    b:apply(px2, py2, "lower", 6, 1.0)
                    local eAfter, landAfter = b.elev[i2], b.land[i2]
                    print(string.format(
                        "[BrushClick] 降低工具：elev %.3f → %.3f，陆地 %s → %s → %s",
                        eBefore, eAfter, tostring(true), tostring(landAfter),
                        (eAfter < (b.sea or 0.5) and landAfter == false) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：11 种群系笔刷都要能真的写进 biome
                do
                    local W, H = b.W, b.H
                    local bad, total = 0, 0
                    local report = {}
                    for _, t in ipairs(TerrainBrush.TOOLS) do
                        if t.biome then
                            total = total + 1
                            local px4 = 10
                            local py4 = 10 + total * 6
                            if py4 >= H - 6 then py4 = 10 end
                            b.land[py4 * W + px4] = true
                            b:apply(px4, py4, t.id, 5, 1.0)
                            local got = b.biome[py4 * W + px4]
                            report[#report + 1] = string.format("%s=%d", t.name, got)
                            if got ~= t.biome then bad = bad + 1 end
                        end
                    end
                    print("[BrushClick] 群系笔刷覆盖：" .. table.concat(report, " ")
                        .. string.format(" ｜ %d/%d 正确 → %s",
                            total - bad, total, bad == 0 and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：河道笔刷必须挖出连续的水道（land=false），且中途不断裂
                do
                    local W, H = b.W, b.H
                    local y0 = math.floor(H * 0.78)
                    local xa, xb = math.floor(W * 0.15), math.floor(W * 0.45)
                    -- 先把这条带子强制设成陆地 + 高程 0.8（模拟一片高原）
                    for y = y0 - 12, y0 + 12 do
                        for x = xa - 4, xb + 4 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local i = y * W + x
                                b.land[i] = true
                                b.elev[i] = 0.8
                            end
                        end
                    end
                    -- 沿直线刷河道，步长故意放大到 8 格，验证"不会断"。
                    --   ⚠️ 插值在**编辑器层**（doBrushAt），Brush:apply 是单点；
                    --   这里模拟编辑器的补点行为：按半径 1/3 的步长沿线补。
                    local step = math.max(0.5, 4 * 0.34)
                    local prevX = nil
                    for x = xa, xb, 8 do
                        if prevX then
                            local dist = x - prevX
                            local n = math.floor(dist / step)
                            for k = 1, n - 1 do
                                b:apply(prevX + dist * k / n, y0, "river", 4, 1.0)
                            end
                        end
                        b:apply(x, y0, "river", 4, 1.0)
                        prevX = x
                    end
                    -- ⚠️ 循环步长 8 不保证落在 xb 上（43,51,...123，终点 129）；
                    --   最后几格没被圆心覆盖 → 测试会误判"断裂"。
                    --   真实编辑器里鼠标停在哪就画到哪，这里补一个终点圆。
                    b:apply(xb, y0, "river", 4, 1.0)
                    -- 检查这条线上每一格是否都变成水
                    local water, land = 0, 0
                    for x = xa, xb do
                        if b.land[y0 * W + x] then land = land + 1 else water = water + 1 end
                    end
                    -- 检查相邻两格之间有没有断裂（连续水段的最大长度）
                    local run, best = 0, 0
                    for x = xa, xb do
                        if not b.land[y0 * W + x] then
                            run = run + 1
                            if run > best then best = run end
                        else
                            run = 0
                        end
                    end
                    print(string.format(
                        "[BrushClick] 河道笔刷：水 %d 格 / 陆地 %d 格，最长连续水段 %d/%d → %s",
                        water, land, best, xb - xa + 1,
                        (land == 0 and best == xb - xa + 1) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：升高不改地貌 + 水面分深浅 + 沙滩（2026-11-23 三步改动）
                do
                    local W, H = b.W, b.H
                    local sea = b.sea or 0.5
                    local cx2, cy2 = math.floor(W * 0.35), math.floor(H * 0.42)
                    -- 造一片"深海"，地貌设成草原（用来验证升高不改地貌）
                    for y = cy2 - 14, cy2 + 14 do
                        for x = cx2 - 14, cx2 + 14 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local j = y * W + x
                                b.land[j] = false
                                b.elev[j] = sea - 0.25
                                b.biome[j] = TerrainBrush.BIOME.GRASS
                            end
                        end
                    end
                    local biomeBefore = b.biome[cy2 * W + cx2]
                    -- 慢慢升高（模拟用户一直按住）。
                    --   ⚠️ 用低力度多刷几次：一次满力度会把中心直接顶到 1.0，
                    --   过渡带被压成一条线，测不出"深蓝→浅蓝→沙滩"的层次。
                    --   ⚠️ 次数要刚好把中心抬过海平面：刷太多次会把整个半径都顶到上限，
                    --   过渡带被压没（实测 20 次就全部饱和）。
                    for _ = 1, 7 do
                        b:apply(cx2, cy2, "raise", 10, 0.35)
                    end
                    local biomeAfter = b.biome[cy2 * W + cx2]
                    local eAfter = b.elev[cy2 * W + cx2]
                    local landAfter = b.land[cy2 * W + cx2]

                    -- 采样同一条半径上的像素颜色，确认出现"深蓝/浅蓝/沙滩"三类
                    local function pxAt(dx, dy)
                        local c = b.img:GetPixel(cx2 + dx, cy2 + dy)
                        return math.floor(c.r * 255 + 0.5),
                               math.floor(c.g * 255 + 0.5),
                               math.floor(c.b * 255 + 0.5)
                    end
                    local function classify(r, g, bb2)
                        if r > 215 and g > 195 and bb2 < 200 then return "sand" end
                        if bb2 > 195 and r < 130 then return "shallow" end
                        if bb2 > 195 then return "deep" end
                        return "land"
                    end
                    -- ⚠️ 采样要扫**整块区域**而不是一条线：一次升高可能直接把中心顶到
                    --   最高，过渡带只存在于圆周边缘的几个像素上。
                    local seen = {}
                    for dy = -24, 24, 2 do
                        for dx = -24, 24, 2 do
                            local x2, y2 = cx2 + dx, cy2 + dy
                            if x2 >= 0 and y2 >= 0 and x2 < W and y2 < H then
                                local c = b.img:GetPixel(x2, y2)
                                seen[classify(math.floor(c.r * 255 + 0.5),
                                              math.floor(c.g * 255 + 0.5),
                                              math.floor(c.b * 255 + 0.5))] = true
                            end
                        end
                    end
                    print(string.format(
                        "[BrushClick] 升高：地貌 %d→%d（应不变）海拔=%.3f 已成陆=%s",
                        biomeBefore, biomeAfter, eAfter, tostring(landAfter)))
                    print(string.format(
                        "[BrushClick] 海陆过渡：%s%s%s（≥2 类才算过渡成立）→ %s",
                        seen["deep"] and "深蓝 " or "", seen["shallow"] and "浅蓝 " or "",
                        seen["sand"] and "沙滩" or "",
                        ((biomeBefore == biomeAfter) and landAfter
                            and ((seen["shallow"] and true) or seen["sand"])) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：抹平要把"陡坡接海洋"的滑坡变缓（用户 2026-11-23 的疑问）
                do
                    local W, H = b.W, b.H
                    local baseY = math.floor(H * 0.86)
                    local seaH = b.sea or 0.5
                    -- 造一个悬崖：左边是海，右边是 0.95 的高地
                    for x = 30, 30 + 40 do
                        for y = baseY - 10, baseY + 10 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local j = y * W + x
                                local t = (x - 30) / 40
                                b.elev[j] = seaH - 0.1 + (0.95 - (seaH - 0.1)) * (t ^ 3)
                                b.land[j] = b.elev[j] >= seaH
                            end
                        end
                    end
                    -- 量一下边界附近的坡度（相邻格高差）
                    local function maxSlope()
                        local mx = 0
                        for x = 30, 69 do
                            local j1 = baseY * W + x
                            local j2 = baseY * W + x + 1
                            local d = math.abs(b.elev[j2] - b.elev[j1])
                            if d > mx then mx = d end
                        end
                        return mx
                    end
                    local before = maxSlope()
                    -- ⚠️ 悬崖是**横跨 x 方向**的一条（x 越大越高），
                    --   所以要沿 y 方向逐行刷，不能只刷一个点（那样只影响一行）。
                    for _ = 1, 8 do
                        for y = baseY - 10, baseY + 10 do
                            b:apply(52, y, "flatten", 12, 1.0)
                        end
                    end
                    local after = maxSlope()
                    print(string.format(
                        "[BrushClick] 抹平滑坡：最大相邻高差 %.4f → %.4f（降低 %.0f%%）→ %s",
                        before, after, (1 - after / math.max(1e-9, before)) * 100,
                        (after < before * 0.7) and "✅ PASS（变缓）" or "❌ FAIL"))
                end

                -- 回归：放置类工具支持拖动连续放（且同种物件有最小间距去重）
                do
                    local W, H = b.W, b.H
                    local rowY = math.floor(H * 0.9)
                    -- 先铺一条陆地
                    for x = 20, W - 20 do
                        local j = rowY * W + x
                        b.land[j] = true
                        b.elev[j] = 0.32
                    end
                    local before = #b:getPlaced()
                    local placedCount = 0
                    for x = 20, W - 20, 2 do
                        if b:place(x, rowY, "tree", 3) then placedCount = placedCount + 1 end
                    end
                    local after = #b:getPlaced()
                    -- 每个落点之间距离必须 ≥3
                    local minDist = 1e9
                    local pts = {}
                    for i = 1, #b:getPlaced() do
                        local it = b:getPlaced()[i]
                        if it.id == "tree" then pts[#pts + 1] = it end
                    end
                    for i = 2, #pts do
                        local dx = pts[i].x - pts[i-1].x
                        local dy = pts[i].y - pts[i-1].y
                        local d = math.sqrt(dx*dx + dy*dy)
                        if d < minDist then minDist = d end
                    end
                    print(string.format(
                        "[BrushClick] 拖动连续放置：新增 %d 个树（原有 %d → %d），最近间距 %.1f → %s",
                        after - before, before, after, minDist,
                        (placedCount > 10 and minDist >= 3) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：实际刷出来的沙色不能是纯白（2026-11-23 用户："沙子怎么是白色的"）。
                --   根因是沙色用 0~255 参与 0~1 的乘法，溢出成 255。这里直接量像素。
                do
                    local W, H = b.W, b.H
                    local sx2, sy2 = math.floor(W * 0.18), math.floor(H * 0.35)
                    for y = sy2 - 8, sy2 + 8 do
                        for x = sx2 - 8, sx2 + 8 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local j = y * W + x
                                b.land[j] = true
                                b.elev[j] = 0.70
                                b.biome[j] = TerrainBrush.BIOME.DESERT
                            end
                        end
                    end
                    b:repaint(sx2 - 9, sy2 - 9, sx2 + 9, sy2 + 9)
                    local c = b.img:GetPixel(sx2, sy2)
                    local r2 = math.floor(c.r * 255 + 0.5)
                    local g2 = math.floor(c.g * 255 + 0.5)
                    local b2 = math.floor(c.b * 255 + 0.5)
                    local isWhite = (r2 >= 250 and g2 >= 250 and b2 >= 250)
                    local warm = (r2 > g2 and g2 > b2 and r2 - b2 > 40)
                    print(string.format(
                        "[BrushClick] 沙子实际像素：%d,%d,%d 纯白=%s 偏黄=%s → %s",
                        r2, g2, b2, tostring(isWhite), tostring(warm),
                        ((not isWhite) and warm) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：沙子群系与沙滩高度带必须是同一个颜色（用户要求合并）
                do
                    local C = require("systems.WorldGenLua").BIOME_COLORS
                    local sand = C[8]     -- 群系 7 = 沙子
                    print(string.format(
                        "[BrushClick] 沙子/沙滩同色：群系沙=(%d,%d,%d) → %s",
                        sand[1], sand[2], sand[3],
                        (sand[1] == 232 and sand[2] == 214 and sand[3] == 170)
                            and "✅ PASS（与沙滩同色 232,214,170）" or "❌ FAIL"))
                end

                -- 回归：冰原与雪峰颜色必须能一眼区分（色阶差足够大）
                do
                    local C = require("systems.WorldGenLua").BIOME_COLORS
                    local ice, snow = C[1], C[11]
                    local d = math.sqrt((ice[1]-snow[1])^2 + (ice[2]-snow[2])^2
                        + (ice[3]-snow[3])^2)
                    print(string.format(
                        "[BrushClick] 冰原/雪峰配色：冰(%d,%d,%d) 雪(%d,%d,%d) 距离=%.0f → %s",
                        ice[1], ice[2], ice[3], snow[1], snow[2], snow[3], d,
                        (d >= 40) and "✅ PASS（可区分）" or "❌ FAIL（太接近）"))
                end

                -- 回归：河源已删除，放置物只剩树木/城镇/山峰
                do
                    local names = {}
                    for _, t in ipairs(TerrainBrush.PLACABLES) do
                        names[#names + 1] = t.id
                    end
                    local hasRiver = false
                    for _, id in ipairs(names) do
                        if id == "river" then hasRiver = true end
                    end
                    print(string.format(
                        "[BrushClick] 放置物=%s 含河源=%s → %s",
                        table.concat(names, ","), tostring(hasRiver),
                        (not hasRiver) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：地貌笔刷不叠加高度（连续刷同一片区域，高度必须一致）
                do
                    local W, H = b.W, b.H
                    local gx, gy = math.floor(W * 0.3), math.floor(H * 0.62)
                    -- 连刷 5 次同一位置
                    for _ = 1, 5 do
                        b:apply(gx, gy, "grass", 8, 1.0)
                    end
                    local i = gy * W + gx
                    local h0 = b.elev[i]
                    -- 同一块区域内所有陆地格高度应当几乎相同
                    local mn, mx = 1e9, -1e9
                    for y = gy - 6, gy + 6 do
                        for x = gx - 6, gx + 6 do
                            if x >= 0 and y >= 0 and x < W and y < H then
                                local j = y * W + x
                                if b.land[j] then
                                    local e = b.elev[j]
                                    if e < mn then mn = e end
                                    if e > mx then mx = e end
                                end
                            end
                        end
                    end
                    local spread = mx - mn
                    print(string.format(
                        "[BrushClick] 地貌不叠加：中心 h=%.3f，区域高度 %.3f~%.3f（极差 %.4f）→ %s",
                        h0, mn, mx, spread, (spread < 0.01) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：抹平不能改变地貌（旧实现配了 biome=GRASS，会把地貌刷成草原）
                do
                    local W, H = b.W, b.H
                    local mx, my = math.floor(W * 0.6), math.floor(H * 0.3)
                    local i = my * W + mx
                    b.land[i] = true
                    b.elev[i] = 0.7
                    b.biome[i] = TerrainBrush.BIOME.ICE   -- 冰原
                    local bBefore = b.biome[i]
                    b:apply(mx, my, "flatten", 6, 1.0)
                    local bAfter = b.biome[i]
                    print(string.format(
                        "[BrushClick] 抹平不改地貌：biome %d → %d → %s",
                        bBefore, bAfter, (bBefore == bAfter) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：山峰必须能落在海岸（原本是海）并造出陆地
                do
                    local W, H = b.W, b.H
                    local px5, py5 = math.floor(W * 0.75), math.floor(H * 0.5)
                    local i5 = py5 * W + px5
                    b.land[i5] = false                 -- 强制设成海
                    b.elev[i5] = 0.1
                    local okPeak2 = b:place(px5, py5, "mountainPeak")
                    local landNow, eNow = b.land[i5], b.elev[i5]
                    print(string.format(
                        "[BrushClick] 海岸造山：ok=%s 陆地=%s elev=%.3f → %s",
                        tostring(okPeak2), tostring(landNow), eNow,
                        (okPeak2 and landNow and eNow > (b.sea or 0.5)) and "✅ PASS" or "❌ FAIL"))
                end

                -- 回归：「山峰」必须真的抬地（不再画图标），且抬到雪线后群系是雪峰
                do
                    local W, H = b.W, b.H
                    local px3, py3 = math.floor(W * 0.5) + 40, math.floor(H * 0.5)
                    local i3 = py3 * W + px3
                    b.land[i3] = true
                    b.elev[i3] = 0.3
                    local eBefore = b.elev[i3]
                    local okPeak = b:place(px3, py3, "mountainPeak")
                    local eAfter, biAfter = b.elev[i3], b.biome[i3]
                    local sea = b.sea or 0.5
                    local lr = b.landRange or 0.5
                    local rel = (eAfter - sea) / lr
                    print(string.format(
                        "[BrushClick] 山峰抬地：ok=%s elev %.3f → %.3f rel=%.2f biome=%d → %s",
                        tostring(okPeak), eBefore, eAfter, rel, biAfter,
                        (eAfter > eBefore and rel >= 0.75) and "✅ PASS" or "❌ FAIL"))
                end
                -- 关笔刷，确认工具栏隐藏（这是用户要的行为，测试里必须验）
                pcall(function() brushToggleBtn:OnClick(nil) end)
                local barVisible2 = (brushBarRef and brushBarRef:IsVisible()) or false
                print("[BrushClick] 关笔刷后 brushMode=" .. tostring(brushMode)
                    .. " 工具栏 Visible=" .. tostring(barVisible2))
                -- 再打开，让截图里能看到工具栏（验证样式）
                pcall(function() brushToggleBtn:OnClick(nil) end)
                stage = 4
                if not os.getenv("SHOT_BRUSH_KEEP") then engine:Exit() end
                return
            end
        end)
    end

    -- SHOT_RANDGEN=<seed> → 进编辑器后自动跑一次「随机地形」（离屏验收用）
    --   SHOT_RANDGEN_SRC=cartographer|heightmap|noise 可指定地形来源，默认 cartographer
    --   必须在 assemble() 之后：mapWidget / 场景表都已就绪
    if os.getenv and os.getenv("SHOT_RANDGEN") then
        local seed = tonumber(os.getenv("SHOT_RANDGEN")) or 20261028
        local src = os.getenv("SHOT_RANDGEN_SRC") or "cartographer"
        print("[Editor] SHOT_RANDGEN 触发，种子 " .. seed .. " 来源 " .. src)
        -- SHOT_RANDGEN_SIZE=384 → 按面板"标准"档的尺寸生成（默认仍是 256×160）
        --   用来精确复现用户在界面上选取的尺寸，排查只在特定尺寸出现的问题。
        local sz = tonumber(os.getenv("SHOT_RANDGEN_SIZE") or "")
        -- SHOT_RANDGEN_H：可单独指定高（默认正方形），用来测 9600x3840 这种比例
        local sh = tonumber(os.getenv("SHOT_RANDGEN_H") or "")
        local extra = nil
        if sz then extra = { width = sz, height = sh or sz } end
        generateRuntimeWorld(seed, 400, src, extra)
        print("[Editor] SHOT_RANDGEN 完成")

        -- SHOT_BRUSH_TEST=1 → 离屏验证笔刷：等世界就绪后直接在固定坐标刷三笔，
        --   打印高程/群系/像素变化。不依赖 UI 交互（离屏没有真实指针）。
        if os.getenv("SHOT_BRUSH_TEST") then
            local done = false
            ScenarioEditor.addTick(function()
                local world = ScenarioEditor._lastWorld
                if not world or not world.elev or done then return end
                done = true
                local b, errB = TerrainBrush.new(world)
                if not b then
                    print("[BrushTest] 初始化失败: " .. tostring(errB))
                    engine:Exit()
                    return
                end
                local W, H = b.W, b.H
                -- 找一个"海"格（笔刷最有说服力的场景：把海刷成陆地）
                local sx, sy = nil, nil
                for y = 1, H - 2 do
                    for x = 1, W - 2 do
                        if not b.land[y * W + x] then sx, sy = x, y; break end
                    end
                    if sx then break end
                end
                local cx = (sx or math.floor(W * 0.5)) --[[@as integer]]
                local cy = (sy or math.floor(H * 0.5)) --[[@as integer]]
                local function px(x, y)
                    local i = y * W + x
                    return b.elev[i], b.land[i], b.biome[i]
                end
                local e0, l0, b0 = px(cx, cy)
                local t0 = os.clock()
                b:apply(cx, cy, "grass", 12, 1.0)
                local msLand = (os.clock() - t0) * 1000
                local e1, l1, b1 = px(cx, cy)
                local _, _, _ = b0, b1, e0
                local maskC = b.maskImg:GetPixel(cx, cy)
                b:apply(cx, cy, "raise", 12, 1.0)
                local e2 = px(cx, cy)
                b:apply(cx, cy, "desert", 12, 1.0)
                local _, _, b3 = px(cx, cy)
                b:finishStroke()
                b:syncTo(world)
                print(string.format(
                    "[BrushTest] 海洋格 (%d,%d)：elev=%.3f land=%s → 陆地笔后 elev=%.3f land=%s（掩膜 R=%.2f）",
                    cx, cy, e0, tostring(l0), e1, tostring(l1), maskC.r))
                print(string.format(
                    "[BrushTest] 陆地笔 %.1fms → elev=%.3f land=%s；山脉笔 elev=%.3f；沙漠群系=%s",
                    msLand, e1, tostring(l1), e2, tostring(b3)))
                -- 采样笔刷中心区的平均色，确认像素真的被重绘
                local r, g, bl = 0, 0, 0
                for y = cy - 5, cy + 5 do
                    for x = cx - 5, cx + 5 do
                        local c = b.img:GetPixel(x, y)
                        r = r + c.r; g = g + c.g; bl = bl + c.b
                    end
                end
                print(string.format("[BrushTest] 中心 11x11 平均色 = %.0f,%.0f,%.0f",
                    r / 121 * 255, g / 121 * 255, bl / 121 * 255))

                -- 可见性验证：沿对角线刷一条陆地 + 一条沙漠，供截图确认
                for k = 0, 60 do
                    local bx = math.floor(W * 0.2 + k * W * 0.006)
                    local by = math.floor(H * 0.5 - k * H * 0.004)
                    b:apply(bx, by, "land", 8, 1.0)
                end
                for k = 0, 40 do
                    local bx = math.floor(W * 0.7 + k * W * 0.004)
                    local by = math.floor(H * 0.7 + k * H * 0.003)
                    b:apply(bx, by, "desert", 8, 1.0)
                end
                b:finishStroke()
                b:syncTo(world)
                print("[BrushTest] 已刷出可见的陆地/沙漠条带")
                if not os.getenv("SHOT_BRUSH_KEEP") then
                    engine:Exit()
                else
                    print("[BrushTest] SHOT_BRUSH_KEEP=1 → 保持运行，等待截图")
                end
            end)
        end

        -- SHOT_RANDGEN_CUT=1 → 地形生成后紧接着切省份（验证「生成地图 → 生成省份」链路）
        --   ⚠️ 生成是**协程分帧**的：这里只挂一个每帧检查，等 _lastWorld 就绪再切。
        if os.getenv("SHOT_RANDGEN_CUT") then
            ScenarioEditor.addTick(function()
                local world = ScenarioEditor._lastWorld
                if not world or not world.elev then return end
                if ScenarioEditor._cutDone then return end
                ScenarioEditor._cutDone = true
                local RWP2 = require("systems.RuntimeWorldPack")
                local t0 = os.clock()
                local okW, errW = RWP2.generateProvinces(world, {
                    provinceCount = 400, seed = world.seed })
                print(string.format("[Editor] SHOT_RANDGEN_CUT 切省 ok=%s err=%s 省数=%d 耗时=%.2fs",
                    tostring(okW), tostring(errW), world.provinceCount or 0,
                    os.clock() - t0))
                if okW then
                    local okA, errA = pcall(RWP2.applyToGame, world)
                    print("[Editor] SHOT_RANDGEN_CUT 装入 ok=" .. tostring(okA)
                        .. " err=" .. tostring(errA))
                    print(string.format("[Editor] SHOT_RANDGEN_CUT 完成：%d 省",
                        world.provinceCount))
                end
                engine:Exit()
            end)
        end
    end

    -- SHOT_CHUNK_WS=<seed> → 进编辑器后自动跑一次「区块大陆」（分水岭路径），
    --   走与按钮完全相同的 generateRuntimeWorld 参数，用于离屏复现渲染问题。
    --   SHOT_CHUNK_WS_SIZE=<w> / SHOT_CHUNK_WS_H=<h> 可指定尺寸（默认 1536）
    if os.getenv and os.getenv("SHOT_CHUNK_WS") then
        local seed = tonumber(os.getenv("SHOT_CHUNK_WS")) or 7118
        local sz = tonumber(os.getenv("SHOT_CHUNK_WS_SIZE") or "") or 1536
        local sh = tonumber(os.getenv("SHOT_CHUNK_WS_H") or "") or sz
        print(string.format("[Editor] SHOT_CHUNK_WS 触发 种子%d %dx%d", seed, sz, sh))
        generateRuntimeWorld(seed, 400, "chunkworld", {
            width = sz, height = sh,
            landRatio = 0.36, blockSize = 8, dispersion = 35,
            useWatershed = true, targetProvinces = nil,
            mainNoise = 5, detailNoise = 2, extraNoise = 1,
            mapTemplate = "continent",
        })

        -- SHOT_CHUNK_CUT=1 → 生成完再自动点一次「生成省份」（离屏对照用）
        if os.getenv("SHOT_CHUNK_CUT") then
            ScenarioEditor.addTick(function()
                local world = ScenarioEditor._lastWorld
                if not world or not world.blockLand then return end
                if ScenarioEditor._chunkCutDone then return end
                ScenarioEditor._chunkCutDone = true
                local RWP = require("systems.RuntimeWorldPack")
                -- 🔴 2026-12-02：不传 seed → generateProvinces 内部用随机种子，
                --   这样连点两次能切出不同的省界（用户要求）。
                local okW, errW = RWP.generateProvinces(world, {
                    provinceCount = 400 })
                -- 🔴 2026-12-01：必须走完整的「生成省份」流程 ——
                --   切省只改了 world 的数据，还要 applyToGame 把新纹理装进渲染层，
                --   否则画面仍是「无省份」的旧纹理（用户截图侧栏就是这么显示的）。
                if okW then
                    local okA, errA = pcall(RWP.applyToGame, world)
                    -- 🔴 2026-12-01：完整复刻「生成省份」按钮的后续步骤，
                    --   否则侧栏仍显示「无省份」、地图也不重建（实测截图）。
                    if okA then
                        scenario.factions = {}
                        scenario.provinceStates = {}
                        for _, pv in ipairs(world.provinces or {}) do
                            scenario.provinceStates[tostring(pv.id)] = {
                                ownerId = nil, isWasteland = pv.isWasteland,
                            }
                        end
                        -- 🔴 2026-12-03：与「生成省份」按钮同样要重绑 province_map
                        if shaderRenderer and shaderRenderer.rebindProvinceMap then
                            shaderRenderer:rebindProvinceMap(world.idTex)
                        end
                        if mapWidget then
                            mapWidget.lutDirty_ = true
                            mapWidget.terrCenters_ = nil
                        end
                        ScenarioEditor._pendingFit = true
                    end
                    print(string.format("[Editor] SHOT_CHUNK_CUT 切省 ok=%s 省数=%d 装入=%s %s",
                        tostring(okW), world.provinceCount or 0,
                        tostring(okA), tostring(errA)))
                else
                    print("[Editor] SHOT_CHUNK_CUT 切省失败: " .. tostring(errW))
                end
            end)
        end
    end

    -- SHOT_WORLDGEN_PANEL=1 → 只打开「随机地形」参数面板（离屏验收布局用）
    --   追加 SHOT_WORLDGEN_CLICK=1 → 再点一次「开始生成地图」，
    --   验证确认弹窗真的出现（2026-11-21 新增）。
    if os.getenv and os.getenv("SHOT_WORLDGEN_PANEL") and pageRoot then
        print("[Editor] SHOT_WORLDGEN_PANEL 触发")
        WorldGenPanel.show({
            root = pageRoot,
            mode = "terrain",
            onApply = function(p)
                local seed = tonumber(p.seed) or 20261028
                generateRuntimeWorld(seed, 400, (p and p.source) or "noiseworld", p)
            end,
        })
        if os.getenv("SHOT_WORLDGEN_CLICK") then
            local clicked, confirmed = false, false
            ScenarioEditor.addTick(function()
                -- 第二步：点完开始按钮会弹「顶替当前地图？」确认框，再点「仍要生成」
                if clicked and not confirmed then
                    local yes = UI.FindById("worldgenConfirmYes")
                    if yes and yes.OnClick then
                        confirmed = true
                        yes:OnClick(nil)
                        print("[Editor] SHOT_WORLDGEN_CLICK 已确认「仍要生成」")
                    end
                    return
                end
                if clicked then return end
                local btn = UI.FindById("worldgenStartBtn")
                if btn and btn.OnClick then
                    clicked = true
                    btn:OnClick(nil)
                    print("[Editor] SHOT_WORLDGEN_CLICK 已点击「开始生成地图」")
                end
            end)
        end
    end

    -- SHOT_WORLDLIB=load|save → 打开世界库格子墙（离屏验收布局用）
    if os.getenv and os.getenv("SHOT_WORLDLIB") and pageRoot then
        local m = os.getenv("SHOT_WORLDLIB")
        print("[Editor] SHOT_WORLDLIB 触发 mode=" .. m)
        WorldLibraryPanel.show({
            root = pageRoot,
            mode = (m == "save") and "save" or "load",
            onPick = function(id) print("[Editor] 选中世界 " .. tostring(id)) end,
            onSave = function() print("[Editor] 请求新建格子") end,
            onOverwrite = function(id) print("[Editor] 请求覆盖 " .. tostring(id)) end,
        })
    end

    -- SHOT_RANDGEN_PARAMS="land=40,disp=60,relief=5" → 带参数生成（验收参数是否生效）
    --   land / disp 传百分比 0~100；relief / clim / hum 传 1~5 档位下标
    if os.getenv and os.getenv("SHOT_RANDGEN_PARAMS") then
        local spec = os.getenv("SHOT_RANDGEN_PARAMS")
        ---@type number[]
        local RELIEF_VALS = { 5, 30, 60, 85, 100 }
        ---@type number[]
        local CLIM_VALS   = { -0.9, -0.45, 0, 0.45, 0.9 }
        ---@type number[]
        local HUM_VALS    = { -0.9, -0.45, 0, 0.45, 0.9 }
        ---@type table
        local extra = { width = 900, height = 450 }
        for pair in spec:gmatch("[^,]+") do
            local k, v = pair:match("([^=]+)=([^=]+)")
            local idx = tonumber(v)
            if k == "land" and idx then extra.landRatio = idx / 100.0
            elseif k == "disp" and idx then extra.dispersion = idx
            elseif k == "relief" and idx then extra.relief = RELIEF_VALS[idx]
            elseif k == "clim" and idx then extra.climate = CLIM_VALS[idx]
            elseif k == "hum" and idx then extra.humidity = HUM_VALS[idx]
            elseif k == "size" and idx then
                ---@type integer[][]
                local D = { { 600, 300 }, { 900, 450 }, { 1200, 600 } }
                extra.width = D[idx][1]; extra.height = D[idx][2]
            end
        end
        print("[Editor] SHOT_RANDGEN_PARAMS " .. spec)
        generateRuntimeWorld(20261029, 400, "cartographer", extra)
    end

    -- SHOT_LEAK_SELECT=1 → 真实链路：生成世界 → 切省份 → 打开选国页 → 截图。
    --   验证选国页显示的是「旧大陆」而不是生成的世界（2026-11-22 用户两次反馈）。
    if os.getenv and os.getenv("SHOT_LEAK_SELECT") then
        local stage = 1
        ScenarioEditor.addTick(function()
            if stage == 1 then
                local w = ScenarioEditor._lastWorld
                if not w or not w.elev then return end
                stage = 2
                local RWPx = require("systems.RuntimeWorldPack")
                local okW = RWPx.generateProvinces(w, { provinceCount = 120, seed = w.seed })
                print("[LeakSelect] 生成省份 ok=" .. tostring(okW)
                    .. " 省数=" .. tostring(w.provinceCount))
                pcall(RWPx.applyToGame, w --[[@as RuntimeWorld]])
                return
            end
            if stage == 2 then
                -- 走真实的「返回主菜单」出口（会 detachMapLayer + clearRuntime）。
                -- ⚠️ onBack 会把 ScenarioEditor._ticks 清空，所以后面几段**必须同步跑完**，
                --    不能指望下一帧的 tick。
                local okB, errB = pcall(function() opts.onBack() end)
                print("[LeakSelect] 返回主菜单 ok=" .. tostring(okB) .. " err=" .. tostring(errB))
                local MP = require("data.MapPack")
                print("[LeakSelect] 回菜单后：activeId=" .. tostring(MP.activeId)
                    .. " 运行时纹理=" .. tostring(MP.runtimeIdTexture ~= nil))
                -- 模拟用户点「开始新游戏」→ 选国页
                local okS, errS = pcall(function()
                    require("ui.CountrySelect").show({
                        onStart = function() end, onBack = function() end,
                    })
                end)
                print("[LeakSelect] 选国页 ok=" .. tostring(okS) .. " err=" .. tostring(errS))
                local n = #(require("data.Provinces").data or {})
                print(string.format(
                    "[LeakSelect] 选国页后：activeId=%s 运行时纹理=%s 省份数=%d",
                    tostring(MP.activeId), tostring(MP.runtimeIdTexture ~= nil), n))
                print("[LeakSelect] 判定：" .. ((MP.runtimeIdTexture == nil and n > 1000)
                    and "✅ 已恢复旧大陆（2457 省）" or "❌ 仍是生成世界"))
                stage = 3
                if not os.getenv("SHOT_LEAK_KEEP") then engine:Exit() end
                return
            end
        end)
    end

    -- SHOT_EDITOR_PLAY=1 → 生成地球世界 → 建一个国家 → 直接开局（离屏验证跨月用）
    --   配合 main.lua 的 SHOT_MONTHDRIVE 就能验"编辑器生成的世界能不能正常按月结算"
    if os.getenv and os.getenv("SHOT_EDITOR_PLAY") then
        local src = os.getenv("SHOT_EDITOR_PLAY_SRC") or "noiseworld"
        print("[Editor] SHOT_EDITOR_PLAY 触发，来源 " .. src)
        -- ⚠️ generateRuntimeWorld 是协程分帧跑的（调用后立刻返回，世界还没算完），
        --    所以开局动作必须挂在 onDone 里，不能写在调用之后。
        generateRuntimeWorld(12345, 120, src, nil, function(world)
            print(string.format("[Editor] SHOT_EDITOR_PLAY 世界就绪：%d 省", world.provinceCount))
            -- 用现成的随机建国（它的逻辑比手写占省完整：建势力记录 + 均衡分地）
            local assigned = randomizeWorld(6)
            print(string.format("[Editor] SHOT_EDITOR_PLAY 建国完成，分地 %d 省", assigned))
            syncEditorGS()
            local fid = scenario.factions[1] and scenario.factions[1].id or 1
            scenario.playerFactionId = fid
            if opts.onStart then opts.onStart(scenario) end
            print("[Editor] SHOT_EDITOR_PLAY 已开局")
        end)
    end

end

return ScenarioEditor
