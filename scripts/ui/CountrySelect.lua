-- ============================================================================
-- CountrySelect.lua - 选择国家界面（照 AoH3 参考图重做 · 手机横屏优先）
-- 布局：左上=三横线开关（展开/收起设置面板）  左=设置面板（默认收起）  中=世界地图
--       右=国家详情卡（默认隐藏：点国家区块出现；再点该国任意区块收起）
-- 详情卡内：图标位为「空槽」预留（科技/军队等图案后续生成后替换）
-- 用法：
--   CountrySelect.show({ onStart=function(factionId, settings) ... end, onBack=function() ... end })
-- ============================================================================

local UI          = require("urhox-libs/UI")
local Factions    = require("data.Factions")
local MapRenderer = require("map.MapRenderer")
local MapPack     = require("data.MapPack")
local Emblem      = require("ui.Emblem")
local StartPreload = require("core.StartPreload")
local StartPreparation = require("core.StartPreparation")

local CountrySelect = {}
-- UI.SetRoot不销毁旧树；旧按钮/地图回调必须自行失效，不能停止新页面的预热。
---@type table|nil
local activePage = nil

-- ---------------------------------------------------------------------------
-- 工具
-- ---------------------------------------------------------------------------

--- 蛮族名特征（按字匹配）
local TRIBAL_KEYS = { "狄", "戎", "胡", "蛮", "夷", "濮" }

local function isTribal(name)
    if type(name) ~= "string" then return false end
    for _, k in ipairs(TRIBAL_KEYS) do
        if name:find(k, 1, true) then return true end
    end
    return false
end

-- 2026-09-16 删：「难度」星级（starCount / starText）
--   用户："选择国家的那个难度……把它取消" —— 那个星级只是**按省份数量粗估**的
--   （≥10 省=5 星，≥7=4 星，≥4=3 星，≥2=2 星，否则 1 星），
--   既不是真难度，也和玩法无关（大不等于难）→ 整块去掉，不再显示


-- 设置项预设（值暂存于本页；难度/AI 侵略度系统接入后由 main 消费）
local DIFFICULTY_OPTS = { "简易", "普通", "困难", "传奇" }
local MODE_OPTS       = { "事件", "沙盒" }
local AGGRESSION_OPTS = { "低", "普通", "高", "疯狂" }
-- 战争迷雾（2026-09-24 用户："我们可以选择要不要这个战争迷雾，就是在选国家里边这个设置"）：
--   开 = 只看得到自己 + 接壤的省（EU4 式）；关 = 全图可见。
--   选项做成两档而不是勾选框，和上面三组的「<< >>」交互保持一致。
local FOG_OPTS        = { "关闭", "开启" }
-- 人物生死（2026-09-28 用户："会不会死就是在设置里面可以设置，就进入游戏不是可以调设置吗"）：
--   开 = 官员/后宫/君主都会随年龄增长、会老死（职位空出来要重新任命，像 CK3）
--   关 = 只有君主会老死，官员/后宫不会（管理负担小，适合休闲玩法）
local MORTALITY_OPTS  = { "关闭", "开启" }
-- 被占省斜纹样式（2026-10-25 用户："放在设置里，可选择每个区块都有还是连在一起，
--   还要细一点"）：
--   STRIPE_WIDTH_OPTS  — 条纹粗细（周期越小越细密）
--   STRIPE_SCOPE_OPTS  — 每个省各画一套（各自断开）/ 全图连续（EU4 式）
--   ⚠️ 这两项是本局生效的显示设置，不写进存档也安全（默认值即当前观感）。
local STRIPE_WIDTH_OPTS = { "极细", "细", "中", "粗" }   -- → 周期 10 / 14 / 22 / 36 texel
local STRIPE_SCOPE_OPTS = { "每省独立", "整片连续" }
-- 占领显示方式（2026-10-26 用户："把设定放在游戏设置里，切换直接占领还是保留条纹"）
--   1 = 保留条纹：地面原主色 + 占领方色斜纹（AoH3 式，能看出"原来是谁的地"）
--   2 = 直接占领：整块变占领方纯色（EU4 割让后的观感，最干净）
local OCC_STYLE_OPTS = { "保留条纹", "直接占领" }

-- 设置项清单（2026-11-30 设置页改版）
--   把「界面显示」和「实际消费点」分开写：标签/选项在这里，生效逻辑在
--   applyRuntimeSetting 里逐项判定 —— 这样"设置是否真的起作用"能被检测出来，
--   而不是只在界面上显示一个好看的值。
--
-- effect：**按当前档位只显示这一档在干什么**（2026-11-30 用户要求：
--   "它不要显示所有的而是显示它现在的"）。之前是"简易：…；传奇：…"把所有档
--   全列出来，手机上又长又难读。现在 effect[i] 就是第 i 档的说明。
--   ⚠️ 必须写**真实改了什么**，不写"会更好玩"这类空话。
--
-- feature：这一项依赖哪个玩法模块（对应 core.Features 的 id）。
--   没装对应模组 / 模组被关掉 → 这一项**整个不显示**（2026-11-30 用户要求：
--   "如果有的需要依赖某些模组，当没有那个模组的时候就没有这个东西"）。
--   不写 feature = 永远显示（属于本体，如难度、迷雾、地图显示）。
local SETTING_SPECS = {
    difficulty = {
        label = "难度", opts = DIFFICULTY_OPTS, page = "game",
        effect = {
            "玩家收入 ×1.2、AI 收入 ×0.8；AI 战力 ×0.8。",
            "收入与战力都是标准值。",
            "AI 收入 ×1.2、AI 战力 ×1.15；玩家收入 ×1.0。",
            "AI 收入 ×1.5、AI 战力 ×1.3；玩家收入 ×0.9。",
        },
    },
    aggression = {
        label = "AI 侵略度", opts = AGGRESSION_OPTS, page = "game",
        effect = {
            "AI 宣战概率 ×0.5，天下相对太平。",
            "AI 宣战概率 ×1.0，标准节奏。",
            "AI 宣战概率 ×1.8，战事明显变多。",
            "AI 宣战概率 ×3.0，四处开战。",
        },
    },
    mode = {
        label = "模式", opts = MODE_OPTS, page = "game",
        effect = {
            "标准玩法。",
            "顶栏多出「沙盒」入口：加资源、改省份归属、强制开战/停战、改关系结盟。其余照常。",
        },
    },
    fog = {
        label = "战争迷雾", opts = FOG_OPTS, page = "game",
        effect = {
            "全图可见，敌方军队和兵力一览无余。",
            "只看得见自己与接壤的省，敌方军队在迷雾中隐藏。",
        },
    },
    mortality = {
        label = "人物生死", opts = MORTALITY_OPTS, page = "game",
        feature = "people",   -- 人物与官制模组 100007
        effect = {
            "人物不会老死，只有君主会（继承照常）。管理负担小。",
            "官员与后宫随年龄老死，职位空缺需重新任命。",
        },
    },
    stripeWidth = {
        label = "被占条纹粗细", opts = STRIPE_WIDTH_OPTS, page = "display",
        effect = {
            "条纹周期 10 texel，最细密。",
            "条纹周期 14 texel，默认。",
            "条纹周期 22 texel，较稀疏。",
            "条纹周期 36 texel，最粗最稀。",
        },
    },
    stripeScope = {
        label = "被占条纹范围", opts = STRIPE_SCOPE_OPTS, page = "display",
        effect = {
            "每个省各画一套条纹，相邻省会错开。",
            "跨省连成一片连续的条纹（EU4 式）。",
        },
    },
    occStyle = {
        label = "占领显示方式", opts = OCC_STYLE_OPTS, page = "display",
        effect = {
            "地面保留原主色，用占领方色的斜纹表示占领。",
            "整块直接变成占领方纯色，不画条纹。",
        },
    },
}

-- 设置持久化（2026-11-30）
--   为什么需要：原来 settings 是选国页的 local 表，关掉页面就没了，
--   只有 fog/mortality 等少数项被复制进 GameState 才留得下 ——
--   难度/侵略度/条纹这些「下次进选国页要不要还记着」的选择每次都被重置。
--   现在落到 settings.json 的 ui.countrySelect 段（与 MusicManager 同一个文件，
--   各写各的键，互不覆盖）。
local UI_SETTINGS_PATH = "settings.json"

--- 读回上次在选国页做过的选择（只取认识的键与合法索引）。
---@return table<string, integer>
local function loadUiSettings()
    local saved = {}
    if not fileSystem or not fileSystem:FileExists(UI_SETTINGS_PATH) then return saved end
    local file = File(UI_SETTINGS_PATH, FILE_READ)
    if not file or not file:IsOpen() then return saved end
    local str = file:ReadString()
    file:Close()
    if not str or str == "" then return saved end
    local ok, data = pcall(cjson.decode, str)
    if not ok or type(data) ~= "table" then return saved end
    local ui = data.ui
    local cs = type(ui) == "table" and ui.countrySelect
    if type(cs) ~= "table" then return saved end
    for key, spec in pairs(SETTING_SPECS) do
        local v = tonumber(cs[key])
        if v and v >= 1 and v <= #spec.opts then saved[key] = math.floor(v) end
    end
    return saved
end

--- 保存选国页设置。**只改 ui.countrySelect 这一段**，其余段落原样写回，
---  否则会和 MusicManager 抢同一个 settings.json（后写的覆盖先写的）。
---@param settings table<string, number>
local function saveUiSettings(settings)
    if not fileSystem then return end
    local data = {}
    if fileSystem:FileExists(UI_SETTINGS_PATH) then
        local rf = File(UI_SETTINGS_PATH, FILE_READ)
        if rf and rf:IsOpen() then
            local str = rf:ReadString()
            rf:Close()
            local ok, decoded = pcall(cjson.decode, str or "")
            if ok and type(decoded) == "table" then data = decoded end
        end
    end
    if type(data.ui) ~= "table" then data.ui = {} end
    local cs = {}
    for key in pairs(SETTING_SPECS) do
        cs[key] = tonumber(settings[key]) or 1
    end
    data.ui.countrySelect = cs
    local okE, json = pcall(cjson.encode, data)
    if not okE then return end
    local file = File(UI_SETTINGS_PATH, FILE_WRITE)
    if not file or not file:IsOpen() then return end
    file:WriteString(json)
    file:Close()
end

-- 存一份到全局，供 main.lua 开局时读取（选国页关闭后 settings 表就没了）
_G.CS_SETTINGS = _G.CS_SETTINGS or {}
-- 上一次落盘的快照：只有值真的变了才写盘，避免每次点箭头都写文件
local lastSavedUi_ = nil

-- ---------------------------------------------------------------------------
-- 主入口
-- ---------------------------------------------------------------------------
---@param opts table {
---   onStart=function(factionId, settings, camState), onBack=function(),
---   mode="start"|"switch",       -- switch = 局内「切换角色」：复用本页，但只换视角、不走开局
---   gameState=table|nil,         -- switch 模式必传：当前这一局的 GameState（地图要画**现归属**）
---   onSpectate=function()|nil,   -- 「观察」= 切看海（playerFactionId = nil）
--- }
function CountrySelect.show(opts)
    opts = opts or {}
    if StartPreparation.isBusy() then return end
    StartPreload.stop()

    -- 🔴 2026-11-22（用户："这是旧大陆然后我生成地图…点新的游戏发现那个旧世界
    --   不是旧世界而是我创建的世界"）：
    --   编辑器「生成地图」会写 MapPack.runtimeIdTexture / runtimeProvinces /
    --   runtime*Texture，把"运行时世界"装成当前地图。而**进入选国页时没有任何代码
    --   清理它** —— 只有点"另一张地图卡"才会走 switchTo → clearRuntime；
    --   若当前激活包本来就是 eu4（生成世界不改 activeId），那张卡是 isActive、
    --   点了直接 return → 运行时世界永远残留 → 选国页显示的是生成的世界，
    --   地图名却还是「旧大陆」（用户截图）。
    --   现在：进页时若 target 包与当前包相同却挂着运行时世界，先清掉并重铺包字段。
    do
        local okR, RWP = pcall(require, "systems.RuntimeWorldPack")
        local MapPackM = require("data.MapPack")
        local needRebuild = false

        -- ① 数据层：还有运行时世界 → 清掉并重铺磁盘包
        if okR and RWP and RWP.clearRuntime
            and MapPackM.runtimeIdTexture ~= nil then
            local had = RWP.clearRuntime()
            if had then
                -- clearRuntime 内部现在会自己铺回包字段并重载（2026-11-22），
                -- 这里不再重复 setActive/reload（重复 reload 实测 8~10 秒）。
                needRebuild = true
                print("[CountrySelect] 进页时清理残留的运行时世界，已恢复磁盘地图包："
                    .. tostring(MapPackM.activeId))
            end
        end

        -- ② 渲染层：3D 层是**单例**，材质上绑着创建时的 terrain_map / province_map。
        --   哪怕数据已经清干净（例如编辑器退出时清过），只要层还在，
        --   它带的仍是那次生成世界的贴图 → 画面还是生成的世界
        --   （2026-11-22 用户第三次截图："旧大陆"里显示生成世界的地形）。
        --   所以进页时无条件拆一次，让下面建页时按当前包重新 ensure。
        do
            local okL, MapLayer = pcall(require, "map.MapLayer")
            if okL and MapLayer and MapLayer.destroy and MapLayer.getShaderRenderer
                and MapLayer.getShaderRenderer() ~= nil then
                MapLayer.destroy()
                needRebuild = true
                print("[CountrySelect] 进页时销毁遗留 3D 层（贴图可能属于上一次世界）")
            end
        end
        if needRebuild then
            print("[CountrySelect] 3D 层将按当前地图包重建：" .. tostring(MapPackM.activeId))
        end
    end

    local page = {}
    activePage = page
    ---@type Panel|nil
    local pageRoot = nil
    local submitting = false
    local submitChildren = {}
    local submitSawDialog = false
    local function pageCurrent()
        return activePage == page and not submitting and not StartPreparation.isBusy()
            and (not pageRoot or UI.GetRoot() == pageRoot)
    end
    local function leavePage()
        if not pageCurrent() then return false end
        activePage = nil
        StartPreload.stop()
        return true
    end

    -- 切换模式：数据源从"静态初始表"换成"当前这一局"，
    -- 否则地图画的是一百年前的开局疆域，跟玩家看到的现状对不上。
    local isSwitch = (opts.mode == "switch")
    local liveGS   = opts.gameState

    -- 布局常量
    local GAP = 10
    -- LEFT_W 现在只给**设置面板**用（它要放三组"标签 + << >>"）。
    -- 左边「地图名」那一列是另一个宽度（2026-09-15 用户："这个占的地方太大了"）：
    --   只需装下地图名（现在最长是「旧大陆」3 个字），150 够用，
    --   比原来窄 100px，全给地图。
    local LEFT_W, RIGHT_W = 252, 300
    local MAPCOL_W = 150

    -- ⚠️ mapWidget 前置声明（2026-11-30）：下面的 applyRuntimeSetting 要在
    --    设置面板里访问它，而真正创建在更靠后的 MapRenderer.create 处。
    --    Lua 的 local 必须先声明后使用，所以这里提前占位。
    local mapWidget

    -- ---------------------------------------------------------------------------
    -- 数据源（两种模式的分叉口：开局查静态表 / 切换查当前局）
    -- ---------------------------------------------------------------------------
    ---@param fid number
    ---@return table|nil
    local function factionById(fid)
        if liveGS then return liveGS.factions[fid] end
        return Factions.getById(fid)
    end

    --- 省 → 归属势力 id
    ---@param pid number
    ---@return number|nil
    local function factionIdByProvince(pid)
        if liveGS then
            local p = liveGS.provinces[pid]
            return p and p.ownerId or nil
        end
        return Factions.getFactionByProvince(pid)
    end

    --- 遍历全部势力（切换模式只列**活着的** —— 灭亡的国家在地图上也没地，选了也没意义）
    ---@return table[]
    local function listFactions()
        local out = {}
        if liveGS then
            for _, f in pairs(liveGS.factions) do
                if f.alive ~= false and f.provinces and #f.provinces > 0 then
                    out[#out + 1] = f
                end
            end
            table.sort(out, function(a, b) return a.id < b.id end)
        else
            for _, f in ipairs(Factions.data or {}) do
                if f.provinces and #f.provinces > 0 then out[#out + 1] = f end
            end
        end
        return out
    end

    -- ---------------------------------------------------------------------------
    -- 上边那排（地图模组）+ 左边那列（地图名）的数据源
    --
    -- 用户拍板的层级（2026-09-15）：
    --     上边那排 = **地图模组**（= 一堆地图包的总称；没命名就只是个空白按钮）
    --       └─ 左边那列 = 这个模组里的**地图名**（现在 1 张：旧大陆）
    --            └─ 中间 = 选中的那张大地图
    --
    -- ⚠️ **「地图模组」这一层现在还不存在**：地图还写在本体 `data/mappacks/eu4.lua` 里，
    --    不是模组。所以这里先摆成"一个模组装下当前所有已注册地图包" ——
    --    等 A15 ⑦「地图注册桥」做完，**只要换掉 listMapModules() 的内部实现**，
    --    上边那排和左边那列不用返工。
    -- ---------------------------------------------------------------------------
    local BASE_MODULE_ID = "__base__"

    ---@return table[] 每个元素 { id, name, packs = { {id, name}, ... } }
    local function listMapModules()
        local packs = {}
        -- 🔴 2026-11-15 修（用户："既然我没有安世界这个模组，那为什么左边还有这个按钮呢"）：
        --   原来直接遍历 MapPack.registry —— 那是**所有已注册的包**，不看模组开关，
        --   所以关掉「世界地图」模组后按钮仍然出现。
        --   改用 listAvailable()：它内部走 MapPack.isDisabled()（含 Features.onMap 判定）。
        for _, item in ipairs(MapPack.listAvailable()) do
            packs[#packs + 1] = { id = item.id, name = item.name or item.id }
        end
        table.sort(packs, function(a, b) return a.id < b.id end)
        -- 本体自带这一个模组：我们给它起个名，别真留空白按钮（认不出来是 bug 还是没名字）
        return { { id = BASE_MODULE_ID, name = "本体", packs = packs } }
    end

    -- 上次的选择优先（settings.json → _G.CS_SETTINGS → 内置默认值），
    --   三处都缺才落默认。这样重进选国页、重开游戏都不会把玩家的选择重置。
    local savedUi = loadUiSettings()
    ---@type table<string, number>
    local settings = {
        -- 难度/侵略度/模式以前每次都被重置成默认值（只从全局读 fog 等几项），
        --   现在统一走同一条读取链。
        difficulty = savedUi.difficulty or tonumber(_G.CS_SETTINGS.difficulty) or 2,
        mode = savedUi.mode or tonumber(_G.CS_SETTINGS.mode) or 1,
        aggression = savedUi.aggression or tonumber(_G.CS_SETTINGS.aggression) or 2,
        fog = savedUi.fog or tonumber(_G.CS_SETTINGS.fog) or 1,
        -- 人物生死：默认**开启**（有生老病死更真实）
        mortality = savedUi.mortality or tonumber(_G.CS_SETTINGS.mortality) or 2,
        -- 被占条纹（2026-10-25）：粗细默认「细」（索引 2），范围默认「每省独立」
        stripeWidth = savedUi.stripeWidth or tonumber(_G.CS_SETTINGS.stripeWidth) or 2,
        stripeScope = savedUi.stripeScope or tonumber(_G.CS_SETTINGS.stripeScope) or 1,
        -- 占领显示方式（2026-10-26）：默认保留条纹（原设计）
        occStyle = savedUi.occStyle or tonumber(_G.CS_SETTINGS.occStyle) or 1,
    }
    _G.CS_SETTINGS = settings     -- 让 main.lua / 其它模块能读到最新选择
    lastSavedUi_ = nil            -- 新页面从"未落盘"开始

    -- ---------------------------------------------------------------
    -- 设置项的实际生效 + 检测（2026-11-30）
    --
    -- 「检测是否真的起作用」分两层，缺一层都不算数：
    --   ① applyRuntimeSetting —— 把值真正送到消费方（而不是只改界面文字）
    --   ② probeSetting        —— 反查消费方当前读到的值，与界面值比对
    --
    -- ⚠️ 已知限制（如实写在界面上，不假装覆盖）：
    --   · 难度/侵略度/模式/人物生死 是**开局参数**，进入游戏后才落进 GameState；
    --     在本页只能确认"值已写入待开局快照"，不能确认本局正在按它结算。
    --   · 条纹/占领样式 在**本局地图已建好之后**才改，3D shader 要等 LUT 重建
    --     （约 0.3 秒内、下一次领土/模式变化）才换色，所以这里只做到"立即请求重建"。
    -- ---------------------------------------------------------------

    --- 该设置项的消费方是谁（界面上显示给玩家看的）
    local CONSUMER = {
        difficulty = "EconomySystem.incomeMultiplier",
        aggression = "AIManager.aggressionMultiplier",
        mode = "GameState.sandboxMode",
        fog = "GameState.fogOfWar / getVisibleProvinces",
        mortality = "CharacterSystem.processYear",
        stripeWidth = "MapShaderRenderer:setStripeStyle",
        stripeScope = "MapShaderRenderer:setStripeStyle",
        occStyle = "MapRenderer._lutColorFor",
    }

    --- 把一项设置真正送到消费方。返回 ok, 说明。
    ---@param key string
    ---@param v number
    ---@return boolean ok, string msg
    local function applyRuntimeSetting(key, v)
        if key == "fog" then
            -- 迷雾是唯一有"本局接口"的玩法项（局内设置面板也是走它）。
            --   没有本局（选国页正常开局）时只记快照，由 main.lua 开局读取。
            if liveGS then
                local okG, GameUI = pcall(require, "ui.GameUI")
                if okG and GameUI and GameUI.setFogOfWar then
                    GameUI.setFogOfWar(v == 2)
                    return true, "已写入本局"
                end
            end
            return true, "记入开局快照"
        elseif key == "stripeWidth" or key == "stripeScope" or key == "occStyle" then
            -- 地图项：立即应用到渲染层 + 请求 LUT 重建
            local okM, MR = pcall(require, "map.MapRenderer")
            if okM and MR then
                if MR.ApplyStripeSettings then MR.ApplyStripeSettings(_G.CS_SETTINGS) end
                if MR.ApplyOccStyle then MR.ApplyOccStyle(_G.CS_SETTINGS) end
            end
            local okL, MapLayer = pcall(require, "map.MapLayer")
            if okL and MapLayer and MapLayer.getShaderRenderer then
                local sr = MapLayer.getShaderRenderer()
                if sr and sr.setStripeStyle and MR and MR.stripePeriodFor then
                    sr:setStripeStyle(MR.stripePeriodFor(settings.stripeWidth), settings.stripeScope == 1)
                end
            end
            -- 本页地图实例还在就下一帧重建 LUT
            --   （颜色函数读 OccStyleIsDirect，脏标记最迟 20 帧内被兜底重建）
            if mapWidget then mapWidget.lutDirty_ = true end
            return true, "已下发渲染层"
        else
            -- 开局参数：值在 _G.CS_SETTINGS 里，main.lua 开局时读取
            return true, "记入开局快照"
        end
    end

    --- 反查消费方当前的值，和界面值比对。
    ---@param key string
    ---@param v number 界面上的值（从 1 开始）
    ---@return boolean verified, string msg
    local function probeSetting(key, v)
        if key == "difficulty" then
            local ok, Eco = pcall(require, "systems.EconomySystem")
            if ok and Eco and Eco.incomeMultiplier then
                -- 同时取玩家/AI 倍率：困难只抬 AI，玩家仍是 ×1.0，只看玩家会误判成没生效
                local gs = { difficulty = v, playerFactionId = 1 }
                local pMul = Eco.incomeMultiplier(gs, { id = 1 })
                local aMul = Eco.incomeMultiplier(gs, { id = 2 })
                -- 战力倍率也一起报，确认战斗侧真的按难度走
                local cMul = 1.0
                local okC, CR = pcall(require, "systems.CombatRules")
                if okC and CR and CR.difficultyCombatMultiplier then
                    cMul = CR.difficultyCombatMultiplier(gs, { id = 2 })
                end
                return true, string.format("玩家收入×%.2f / AI收入×%.2f / AI战力×%.2f",
                    pMul, aMul, cMul)
            end
            return false, "经济系统不可用"
        elseif key == "aggression" then
            local ok, AI = pcall(require, "ai.AIManager")
            if ok and AI and AI.aggressionMultiplier then
                local mul = AI.aggressionMultiplier({ aggression = v })
                return true, string.format("宣战概率×%.1f", mul)
            end
            return false, "AI 不可用"
        elseif key == "fog" then
            if liveGS then
                return (liveGS.fogOfWar == true) == (v == 2), liveGS.fogOfWar and "本局：开" or "本局：关"
            end
            return true, "下次开局生效"
        elseif key == "mortality" then
            if liveGS then
                return (liveGS.mortalityEnabled ~= false) == (v == 2),
                    (liveGS.mortalityEnabled ~= false) and "本局：开" or "本局：关"
            end
            return true, "下次开局生效"
        elseif key == "mode" then
            if liveGS then
                return (liveGS.sandboxMode == true) == (v == 2),
                    liveGS.sandboxMode and "本局：沙盒" or "本局：事件"
            end
            return true, "下次开局生效"
        elseif key == "stripeWidth" then
            local ok, MR = pcall(require, "map.MapRenderer")
            if ok and MR and MR.stripePeriodFor then
                return true, string.format("周期 %d texel", MR.stripePeriodFor(v))
            end
            return false, "地图渲染不可用"
        elseif key == "stripeScope" then
            local ok, MR = pcall(require, "map.MapRenderer")
            if ok and MR and MR.stripePeriodFor then
                local d = MR.debugStripeDeps and MR.debugStripeDeps()
                if d then
                    return (d.perProvince == (v == 1)),
                        d.perProvince and "当前：每省独立" or "当前：整片连续"
                end
                return true, "已同步"
            end
            return false, "地图渲染不可用"
        elseif key == "occStyle" then
            local ok, MR = pcall(require, "map.MapRenderer")
            if ok and MR and MR.OccStyleIsDirect then
                return MR.OccStyleIsDirect() == (v == 2),
                    MR.OccStyleIsDirect() and "当前：直接占领" or "当前：保留条纹"
            end
            return false, "地图渲染不可用"
        end
        return false, "未知设置"
    end
    local selected = nil

    -- 前置声明（select/deselect 会引用，实际在下方创建）
    ---@type Panel
    local infoCard
    ---@type Button
    local startBtn
    ---@type Panel
    local settingsHolder

    -- 详情卡文字引用
    local titleLabel, emblemDot
    local infoPolityLabel, infoFaithLabel, infoLeaderLabel
    local infoProvLabel, infoArmyLabel, infoGoldLabel, infoFoodLabel
    local infoFlagPanel                  -- 旗帜位容器（旗子本体 2026-09-17 换成 Emblem）
    local infoFlagInner                  -- container 里挂的那面旗（换国时重挂）

    local function updateInfo(f)
        titleLabel:SetText(f.name or ("#" .. tostring(f.id)))
        emblemDot.props.backgroundColor = f.color or { 150, 150, 150, 255 }
        infoPolityLabel:SetText(isTribal(f.name) and "部族" or "诸侯")
        infoFaithLabel:SetText("未定")          -- 宗教系统占位
        infoLeaderLabel:SetText("—")            -- 领袖数据未接入
        infoProvLabel:SetText(tostring(#(f.provinces or {})))
        -- ⚠️ 必须 math.floor：这三个是 number（月度结算会产生小数），
        --    而 string.format("%d", 3.7) 在 Lua 5.4 会**直接抛**
        --    "bad argument #2 to 'format' (number has no integer representation)"。
        --    实战后果：开局几十个月后，在选国/切换角色页点儿国家，整个页面直接崩掉。
        infoArmyLabel:SetText(string.format("%d", math.floor(f.armySize or 0)))
        infoGoldLabel:SetText(string.format("%d", math.floor(f.gold or 0)))
        infoFoodLabel:SetText(string.format("%d", math.floor(f.food or 0)))
        -- 2026-09-17：倾向/评语不再展示（见下方卡片布局处的说明）
        -- 旗帜（2026-09-17）：**锦旗式**（不带杆）+ 国名首字
        if infoFlagInner then
            infoFlagInner:ClearChildren()
            infoFlagInner:AddChild(Emblem.MakeCloth(f, "army", 84))
        end
    end

    --- 显示/隐藏详情卡
    ---@param v boolean
    local function showCard(v)
        if not infoCard then return end
        if v then infoCard:Show() else infoCard:Hide() end
    end

    --- 开始按钮启用态（未选国家时禁用）
    ---@param v boolean
    local function setStartEnabled(v)
        if not startBtn then return end
        v = v and pageCurrent()
        startBtn:SetDisabled(not v)
        -- 禁用态别太淡：0.45 在手机上几乎看不见 → 0.62
        startBtn:SetOpacity(v and 1 or 0.62)
    end

    -- main可先弹缺依赖/二次确认而未接受开局；取消后仍是本选国页，不能永久作废。
    -- 等待期间仅本页submitting锁，根Update看到确认新增子节点消失后恢复；不调用/改MDD。
    local function recoverSubmission()
        if not submitting or activePage ~= page or not pageRoot then return end
        if StartPreparation.isBusy() or UI.GetRoot() ~= pageRoot then
            activePage = nil
            return
        end
        for _, child in ipairs(pageRoot:GetChildren()) do
            if not submitChildren[child] then
                submitSawDialog = true
                return
            end
        end
        if submitSawDialog then
            submitting = false
            setStartEnabled(selected ~= nil)
            if not isSwitch then StartPreload.start() end
        end
    end
    local function submit(callback)
        if not pageCurrent() or not pageRoot then return end
        submitting, submitSawDialog, submitChildren = true, false, {}
        for _, child in ipairs(pageRoot:GetChildren()) do submitChildren[child] = true end
        StartPreload.stop()
        setStartEnabled(false)
        local ok, result = pcall(callback)
        recoverSubmission()
        if activePage == page and not submitSawDialog and not StartPreparation.isBusy()
            and UI.GetRoot() == pageRoot then
            -- 没有确认UI且回调没有进入准备：保留原页，下一次点击可重试。
            submitting = false
            setStartEnabled(selected ~= nil)
            if not isSwitch then StartPreload.start() end
        end
        if not ok then error(result, 0) end
    end

    --- 选中某国：显示详情卡 + 地图整国高亮（镜头不动）
    ---@param f table
    local function select(f)
        if not pageCurrent() or not f then return end
        selected = f
        updateInfo(f)
        showCard(true)
        setStartEnabled(true)
        -- 地图同步整国高亮（2026-09-18）：点地图进来的选中由地图自己设过了，
        --   但「随机角色」按钮/自动选中这些**不经过地图**的路径不会设 ——
        --   这里补一次，保证"卡片显示谁，地图就亮谁"。
        --   粒度显式给 "faction"：选国页只按国家选（不钻省）。
        if mapWidget and f.provinces and f.provinces[1] then
            mapWidget:setSelectedProvince(f.provinces[1], "faction")
        end
    end

    --- 取消选中：收起详情卡 + 清除地图整国高亮（镜头保持原位）
    local function deselect()
        if not pageCurrent() then return end
        selected = nil
        showCard(false)
        setStartEnabled(false)
        if mapWidget then
            -- 清地图的选中省 = 清整国高亮
            -- （选国页这张图没传 shaderRenderer，所以真正生效的是 selectedProvinceId=nil，
            --   矢量那条路径读的就是它；游戏里那张图有 shaderRenderer，还会顺带清 shader 高亮）
            mapWidget:setSelectedProvince(nil)
        end
        print("[CountrySelect] 取消选中（收起介绍卡 + 清整国高亮）")
    end

    local function selectById(provId)
        local fid = provId and factionIdByProvince(provId) or nil
        local f = fid and factionById(fid)
        if not f then
            -- 点到**海洋/空白**（provId = nil），或点到**无主省份**（沙漠废土、无归属）
            -- → 当作"取消选中"。
            --
            -- 🔴 2026-09-15 用户反馈修的就是这里：
            --    原来第一行是 `if not provId then return end` —— 把"点空"直接吞掉了。
            --    地图那边点空会自己把 selectedProvinceId 清成 nil（画面上高亮就没了），
            --    但**右边的详情卡不会消失** —— 于是出现"国家不亮了、介绍还挂着"的矛盾状态。
            --    这里改成走 deselect()：收卡片 + 停用「开始」按钮，顺带再清一次地图选中。
            deselect()
            return
        end
        if selected and selected.id == f.id then
            deselect()          -- 再点同一国家的任意区块：收起介绍
        else
            select(f)           -- 点其他国家：切换介绍
        end
    end

    -- -------------------------------------------------------------------------
    -- -------------------------------------------------------------------------
    -- 设置：整页覆盖层（2026-11-30 用户要求）
    --   原来是一条 252 宽的窄长条贴在右下角，要往下排 8 组「标签 + << >>」，
    --   手机上既点不准、又把地图挡掉一竖条；而且每行红绿相间（TONE_RED/TONE_GREEN）
    --   看着很乱。现在改成：
    --     · 整页覆盖（压暗背景 + 居中大面板），不再是一条
    --     · 统一金漆木牌配色，红/绿只留给"检测失败/成功"一个语义
    --     · 分两页：第一页「玩法」、第二页「显示」
    --     · 每项 = 标题 / 当前值 / 左右箭头 / 说明；改值立即下发到消费方
    -- -------------------------------------------------------------------------
    local SK = require("ui.UISkin").COLORS
    -- 统一配色（全部取自 UISkin，和游戏内其它面板同一套）
    local CARD_BG    = SK.panelBgSoft
    local CARD_LINE  = SK.panelBorder
    local VALUE_BG   = SK.inkBtn
    local VALUE_HG   = SK.inkBtnHover
    local VALUE_PRS  = SK.inkBtnPress
    local MUTED_TXT  = SK.textDim

    local settingsPage = "game"          -- "game" | "display"

    --- 一行设置卡片：标题 / 当前值 / 左右箭头 / 说明
    local function settingRow(key)
        local spec = SETTING_SPECS[key]
        ---@type string[]
        local opts = spec.opts
        local title = UI.Label {
            text = spec.label, fontSize = 14, fontFamily = "gufeng", fontWeight = "bold",
            fontColor = SK.text, flexGrow = 1,
        }
        ---@param v number
        local function optText(v) return opts[v] or "" end
        local valueLabel = UI.Label {
            text = optText(tonumber(settings[key]) or 1), fontSize = 15, fontFamily = "gufeng",
            fontWeight = "bold", fontColor = SK.gold, textAlign = "center",
        }
        local detailLabel = UI.Label {
            text = "", fontSize = 10, fontColor = MUTED_TXT,
            whiteSpace = "normal", maxLines = 3,
        }
        --- 说明只显示**当前档位**在干什么（不把其它档全列出来）
        ---@type string[]
        local effects = spec.effect
        local function refreshDetail()
            local v = tonumber(settings[key]) or 1
            detailLabel:SetText(effects[v] or "")
        end
        local function refresh()
            valueLabel:SetText(optText(tonumber(settings[key]) or 1))
            refreshDetail()
        end
        refreshDetail()

        --- 跑一次检测。结果**只写日志**，不显示在界面上（2026-11-30 用户要求）。
        ---   保留检测是因为它确实能抓到"设置没贯通"这类问题（本轮就抓到过
        ---   选国页从不应用条纹/占领样式），只是不再拿绿色字糊在玩家眼前。
        local function showProbe()
            local cur = tonumber(settings[key]) or 1
            local okP, msgP = probeSetting(key, cur)
            if okP then
                print(string.format("[Settings] %s=%d ✓ %s · %s",
                    key, cur, tostring(CONSUMER[key] or ""), tostring(msgP)))
            else
                print(string.format("[Settings] %s=%d ✗ 未生效：%s",
                    key, cur, tostring(msgP or "未知")))
            end
        end

        --- 值变化后：刷新文字 → 应用 → 落盘 → 检测
        local function commit()
            refresh()
            _G.CS_SETTINGS = settings
            local cur = tonumber(settings[key]) or 1
            applyRuntimeSetting(key, cur)
            -- 落盘（只在真的变了时写，避免每次点箭头都 IO）
            local snapshot = {}
            for k in pairs(SETTING_SPECS) do snapshot[k] = settings[k] end
            local changed = true
            if lastSavedUi_ then
                changed = false
                for k, v in pairs(snapshot) do
                    if lastSavedUi_[k] ~= v then changed = true break end
                end
            end
            if changed then
                lastSavedUi_ = snapshot
                saveUiSettings(settings)
            end
            showProbe()
        end

        -- 建行时就跑一次检测：打开设置页立刻看到「是否真的生效」，
        --   不用先点箭头才知道（2026-11-30 用户要求"检测这些是否真的起作用"）。
        showProbe()

        local function arrowBtn(txt, d)
            return UI.Button {
                text = txt, width = 44, height = 34, fontSize = 15,
                fontFamily = "gufeng", fontWeight = "bold",
                textColor = SK.lacquerText,
                backgroundColor = VALUE_BG,
                hoverBackgroundColor = VALUE_HG,
                pressedBackgroundColor = VALUE_PRS,
                borderRadius = 3,
                borderWidth = 1, borderColor = CARD_LINE,
                hoverBorderColor = SK.gold,
                onClick = function()
                    print("[Settings] 箭头点击 " .. key .. " d=" .. d)
                    if not pageCurrent() then return end
                    local n = #spec.opts
                    settings[key] = ((settings[key] - 1 + d) % n) + 1
                    commit()
                end,
            }
        end

        local row = UI.Panel {
            width = "100%", flexDirection = "column", gap = 5,
            paddingTop = 8, paddingBottom = 8, paddingLeft = 10, paddingRight = 10,
            backgroundColor = CARD_BG, borderRadius = 3,
            borderWidth = 1, borderColor = CARD_LINE,
            children = {
                UI.Panel {
                    width = "100%", flexDirection = "row", alignItems = "center", gap = 8,
                    children = {
                        title,
                        arrowBtn("<<", -1),
                        UI.Panel {
                            width = 104, height = 34, borderRadius = 3,
                            backgroundColor = VALUE_BG,
                            justifyContent = "center", alignItems = "center",
                            children = { valueLabel },
                        },
                        arrowBtn(">>", 1),
                    },
                },
                detailLabel,
            },
        }
        return row
    end

    --- 这一项现在是否可用：依赖的玩法模组没装/被关掉 → 不显示。
    ---   `feature` 走 core.Features（内部查 ModManager 的当前游玩集）；
    ---   出错时返回 true（不误伤，与 Features.on 口径一致）。
    ---@param spec table
    ---@return boolean
    local function settingAvailable(spec)
        if not spec.feature then return true end
        local ok, Features = pcall(require, "core.Features")
        if not ok or type(Features) ~= "table" or type(Features.on) ~= "function" then
            return true
        end
        local okE, enabled = pcall(Features.on, spec.feature)
        if not okE then return true end
        return enabled ~= false
    end

    --- 当前页要显示的设置项（顺序固定，不随 pairs 乱序）
    local PAGE_ORDER = {
        game    = { "difficulty", "aggression", "mode", "fog", "mortality" },
        display = { "stripeWidth", "stripeScope", "occStyle" },
    }
    local PAGE_TITLE = { game = "第一页 · 玩法", display = "第二页 · 显示" }

    local pageBody      -- 前置声明：切换页时整体重建
    local pageTitleLabel
    ---@type Button|nil
    local pagePrevBtn    -- buildPage 要更新它的文字，故前置声明
    local pageTabs = {}
    local function buildPage()
        ---@type Widget[]
        local children = {}
        local order = PAGE_ORDER[settingsPage]
        if not order then return end
        for _, key in ipairs(order) do
            -- 依赖的模组没装 → 这一项整个不显示（不是灰掉，是不出现）
            local spec = SETTING_SPECS[key]
            if spec and settingAvailable(spec) then
                children[#children + 1] = settingRow(key)
            end
        end
        -- 整页都被模组过滤空了 → 给一句说明，避免玩家看到白页以为坏了
        if #children == 0 then
            children[1] = UI.Label {
                text = "本页的设置都依赖尚未启用的模组。到主菜单「游玩集」里启用对应模组后，此处才会出现这些选项。",
                fontSize = 11, fontColor = MUTED_TXT, whiteSpace = "normal",
            }
        end
        local body = UI.Panel {
            width = "100%", gap = 10, flexDirection = "column",
            children = children,
        }
        if pageBody then
            pageBody:ClearChildren()
            pageBody:AddChild(body)
        end
        if pageTitleLabel then
            pageTitleLabel:SetText(PAGE_TITLE[settingsPage] or "")
        end
        -- 翻页按钮文字跟着当前页走（放在这里统一处理：顶部标签、底部按钮、
        --   离屏钩子三条路径切页都会经过 buildPage）
        if pagePrevBtn then
            pagePrevBtn:SetText((settingsPage == "game") and "下一页 →" or "← 上一页")
        end
        for _, item in ipairs(pageTabs) do
            local active = (item.id == settingsPage)
            item.btn:SetText((active and "【" or "") .. item.label .. (active and "】" or ""))
            item.btn:SetStyle({
                backgroundColor = active and SK.vermilion or VALUE_BG,
                textColor = active and SK.vermilionTxt or SK.lacquerText,
                borderColor = active and SK.vermilionLn or CARD_LINE,
            })
        end
    end

    local function pageTabBtn(id, label)
        local btn = UI.Button {
            text = label, flexGrow = 1, flexBasis = 0, height = 42, fontSize = 15,
            fontFamily = "gufeng", fontWeight = "bold",
            backgroundColor = VALUE_BG, textColor = SK.lacquerText,
            hoverBackgroundColor = VALUE_HG, pressedBackgroundColor = VALUE_PRS,
            borderRadius = 3, borderWidth = 1, borderColor = CARD_LINE,
            hoverBorderColor = SK.gold,
            onClick = function()
                if not pageCurrent() then return end
                settingsPage = id
                buildPage()
            end,
        }
        pageTabs[#pageTabs + 1] = { id = id, label = label, btn = btn }
        return btn
    end

    pageBody = UI.Panel { width = "100%", gap = 10, flexDirection = "column", children = {} }
    pageTitleLabel = UI.Label {
        text = PAGE_TITLE[settingsPage], fontSize = 11, fontColor = MUTED_TXT,
    }

    local closeSettingsBtn = UI.Button {
        text = "完成", width = 96, height = 44, fontSize = 16,
        fontFamily = "gufeng", fontWeight = "bold",
        textColor = SK.vermilionTxt,
        backgroundColor = SK.vermilion,
        hoverBackgroundColor = SK.vermilionHov,
        pressedBackgroundColor = SK.vermilionPrs,
        borderRadius = 3, borderWidth = 1, borderColor = SK.vermilionLn,
        onClick = function()
            if not pageCurrent() then return end
            settingsHolder:Hide()
            if selected then showCard(true) end   -- 关设置 → 国家卡回来
        end,
    }

    --- 翻页：只有两页，所以是切换
    local function switchPage()
        settingsPage = (settingsPage == "game") and "display" or "game"
        buildPage()   -- buildPage 内统一刷新翻页按钮文字
    end
    pagePrevBtn = UI.Button {
        text = "下一页 →", flexGrow = 1, flexBasis = 0, height = 38, fontSize = 13,
        fontFamily = "gufeng", textColor = SK.lacquerText,
        backgroundColor = VALUE_BG, hoverBackgroundColor = VALUE_HG,
        pressedBackgroundColor = VALUE_PRS, borderRadius = 3,
        borderWidth = 1, borderColor = CARD_LINE, hoverBorderColor = SK.gold,
        onClick = function() if pageCurrent() then switchPage() end end,
    }
    local pageNextBtn = UI.Button {
        text = "完成", width = 96, height = 38, fontSize = 13,
        fontFamily = "gufeng", textColor = SK.lacquerText,
        backgroundColor = VALUE_BG, hoverBackgroundColor = VALUE_HG,
        pressedBackgroundColor = VALUE_PRS, borderRadius = 3,
        borderWidth = 1, borderColor = CARD_LINE, hoverBorderColor = SK.gold,
        onClick = function()
            if not pageCurrent() then return end
            settingsHolder:Hide()
            if selected then showCard(true) end
        end,
    }

    local settingsPanel = UI.Panel {
        id = "csSettingsPanel",        -- 给离屏 SHOT_RECT 量尺寸用
        width = 560, height = "90%",
        backgroundColor = CARD_BG,
        borderRadius = 3, padding = 14,
        borderWidth = 1, borderColor = CARD_LINE,
        flexDirection = "column", gap = 12,
        children = {
            -- 题签行
            UI.Panel {
                width = "100%", flexDirection = "row", alignItems = "center",
                children = {
                    UI.Label { text = "设　置", fontSize = 20, fontFamily = "gufeng",
                               fontWeight = "bold", fontColor = SK.gold, flexGrow = 1 },
                    closeSettingsBtn,
                },
            },
            UI.Divider { color = SK.divider, thickness = 1 },
            -- 分页按钮
            UI.Panel {
                width = "100%", flexDirection = "row", gap = 10,
                children = {
                    pageTabBtn("game", "玩法"),
                    pageTabBtn("display", "显示"),
                },
            },
            -- 当前页说明
            pageTitleLabel,
            -- 条目区（可滚动：矮屏/手机竖屏下 5 行放不下）
            UI.ScrollView {
                width = "100%", flexGrow = 1, flexBasis = 0,
                scrollY = true, showScrollbar = true,
                children = { pageBody },
            },
            -- 翻页（手机上顶部分页按钮偏远，底部再给一组）
            UI.Panel {
                width = "100%", flexDirection = "row", gap = 10,
                children = { pagePrevBtn, pageNextBtn },
            },
        },
    }

    -- 覆盖层容器：整页、压暗背景、居中 —— 不再是窄长条
    settingsHolder = UI.Panel {
        id = "settingsOverlay",        -- 离屏钩子 SHOT_SETTINGS 靠这个 id 找它
        position = "absolute",
        top = 0, left = 0, right = 0, bottom = 0,
        justifyContent = "center", alignItems = "center",
        backgroundColor = { 0, 0, 0, 150 },
        pointerEvents = "auto",
        children = { settingsPanel },
    }
    settingsHolder:Hide()   -- 默认收起（点底栏「设置」展开）
    buildPage()             -- 建完再填第一页（先有 pageBody 再填，避免 nil）

    -- 离屏验证钩子：SHOT_SETTINGS_STEP=<key>,<d>
    --   直接按一次该行的箭头，验证"值变化 → 应用 → 落盘 → 检测"整条链。
    --   走的是和真机点击完全相同的 commit()，不是另一套分支。
    if os.getenv and os.getenv("SHOT_SETTINGS_PAGE") then
        local pg = os.getenv("SHOT_SETTINGS_PAGE")
        if PAGE_ORDER[pg] then
            settingsPage = pg
            buildPage()
            print("[Settings] SHOT_SETTINGS_PAGE → " .. pg)
        end
    end
    if os.getenv and os.getenv("SHOT_SETTINGS_STEP") then
        local k, d = os.getenv("SHOT_SETTINGS_STEP"):match("^([%w_]+),([%-%d]+)$")
        if k and SETTING_SPECS[k] then
            local n = #SETTING_SPECS[k].opts
            settings[k] = ((settings[k] - 1 + (tonumber(d) or 1)) % n) + 1
            -- 走和真机点击相同的一条链：应用 → 落盘 → 检测。
            --   不依赖行已建：钩子可能在"当前页不含该行"时触发（如 occStyle 在第二页）。
            local curV = tonumber(settings[k]) or 1
            applyRuntimeSetting(k, curV)
            local snap = {}
            for kk in pairs(SETTING_SPECS) do snap[kk] = settings[kk] end
            lastSavedUi_ = snap
            saveUiSettings(settings)
            _G.CS_SETTINGS = settings
            buildPage()
            ---@type string[]
            local stepOpts = SETTING_SPECS[k].opts
            local stepVal = tonumber(settings[k]) or 1
            print(string.format("[Settings] SHOT_SETTINGS_STEP %s → %d（%s）",
                k, stepVal, stepOpts[stepVal] or "?"))
        else
            print("[Settings] ⚠️ SHOT_SETTINGS_STEP 无效：" .. tostring(os.getenv("SHOT_SETTINGS_STEP")))
        end
    end

    -- -------------------------------------------------------------------------
    -- 上边那排：地图模组（用户："上边是地图包"→ 后来澄清是**所有地图包的总称**）
    -- -------------------------------------------------------------------------
    local modules = listMapModules()
    ---@type Widget[]
    local moduleChildren = {}
    for _, m in ipairs(modules) do
        local isActive = (m.id == BASE_MODULE_ID)   -- 现在只有一个模组，恒为选中
        moduleChildren[#moduleChildren + 1] = UI.Button {
            height = 40, borderRadius = 8,
            paddingLeft = 24, paddingRight = 24,
            justifyContent = "center", alignItems = "center",
            backgroundColor = isActive and { 96, 26, 32, 255 } or { 34, 30, 28, 230 },
            hoverBackgroundColor = { 118, 40, 42, 255 },
            pressedBackgroundColor = { 78, 22, 26, 255 },
            borderWidth = 1,
            borderColor = isActive and { 214, 172, 96, 220 } or { 96, 84, 68, 170 },
            onClick = function()
                if not isActive then
                    print("[CountrySelect] 点选地图模组 " .. tostring(m.name)
                        .. "（多模组还没做：等 A15⑦ 地图注册桥）")
                end
            end,
            children = {
                UI.Label {
                    -- 没命名 → 空白按钮（用户要的行为："没有名字就只是一个空白的按钮"）
                    text = m.name or "",
                    fontSize = 15, fontFamily = "gufeng", fontWeight = "bold",
                    fontColor = isActive and { 248, 226, 170, 255 } or { 206, 194, 176, 225 },
                },
            },
        }
    end

    -- 地图包多了要能横向滚（2026-09-15 用户："最上面地图包也是"）
    -- 注意：ScrollView 里那层要用 flexDirection=row + height="100%"，
    -- 否则按钮会被拉成整行高、垂直居中失效。
    local moduleBar = UI.Panel {
        width = "100%", height = 56,
        flexDirection = "row", alignItems = "center",
        paddingLeft = 10, paddingRight = 10,
        backgroundColor = { 22, 18, 16, 255 },
        borderBottomWidth = 1, borderBottomColor = { 110, 84, 56, 170 },
        children = {
            UI.ScrollView {
                width = "100%", height = "100%",
                scrollX = true, scrollY = false,
                showScrollbar = true,
                children = {
                    UI.Panel {
                        flexDirection = "row", alignItems = "center",
                        gap = 8, height = "100%",
                        children = moduleChildren,
                    },
                },
            },
        },
    }

    -- -------------------------------------------------------------------------
    -- 左边那列：当前地图模组里的地图名（用户："左边的也是这个地图的名字"）
    --   点别的图 = 热切换（2026-09-15 接上）：MapPack.switchTo（字段+省份数据+渲染常量）
    --   + 整页重建。
    --   ⚠️ 只有"还没开局"能换——局内（mode="switch"，见 isSwitch）不允许：
    --      世界数据（省份归属/势力/军队/存档）全按省份 id 存，换包 = 换整套 id 空间，
    --      换完世界就对不上（P 社换图 mod = 旧存档报废，同理）。
    --      局内这一列显示为禁用 + 一行说明。
    -- -------------------------------------------------------------------------
    local curModule = modules[1]
    local mapColTitle = UI.Panel {
        width = "100%", height = 28,
        justifyContent = "center", alignItems = "center",
        children = {
            UI.Label { text = "地　图", fontSize = 12, fontFamily = "gufeng",
                       fontWeight = "bold", fontColor = { 190, 160, 110, 220 } },
        },
    }
    -- 只有"地图行"进滚动区，标题留在外面（滚的时候标题不该跟着跑）
    ---@type Widget[]
    local mapColRows = {}
    for _, p in ipairs(curModule.packs or {}) do
        local isActive = (p.id == MapPack.activeId)
        -- 局内：非当前地图的行禁用（世界数据按省份 id 存，换包会对不上；见上方注释）
        local locked = isSwitch and not isActive
        mapColRows[#mapColRows + 1] = UI.Button {
            id = "csMap_" .. tostring(p.id),   -- 给离屏 SHOT_CLICK 用（如 csMap_world）
            width = "100%", height = 38,
            borderRadius = 8,
            disabled = locked,
            backgroundColor = isActive and { 96, 26, 32, 255 } or { 34, 30, 28, 230 },
            disabledBackgroundColor = { 26, 23, 22, 205 },
            hoverBackgroundColor = { 118, 40, 42, 255 },
            pressedBackgroundColor = { 78, 22, 26, 255 },
            borderWidth = 1,
            borderColor = locked and { 66, 58, 50, 150 }
                or (isActive and { 214, 172, 96, 220 } or { 96, 84, 68, 170 }),
            onClick = function()
                if not pageCurrent() then return end
                -- 局内兜底：按钮已灰，但指针层万一没拦，这里也不能真换（见上方注释）
                if isSwitch then
                    print("[CountrySelect] 局内不能换地图（世界数据按省份 id 存，换包会对不上）")
                    return
                end
                if isActive then return end
                -- 换地图（2026-09-15 接上；以前这里只打日志，所以"点了没反应"）
                --   `MapPack.switchTo` 负责：包的字段 + 整套省份数据 + 渲染常量/空间索引
                --   剩下的"作废的东西"（这张预览地图 widget、底图缓存）最省事也最不会错的
                --   处理方式 = **把这一页整个重建一遍** —— 选国页是纯预览、没有世界状态，
                --   重建代价很小，而且不会漏掉任何一个"按旧包算好"的东西。
                print(string.format("[CountrySelect] 换地图 → %s（%s）", tostring(p.name), tostring(p.id)))
                StartPreload.stop()
                if not MapPack.switchTo(p.id) or MapPack.activeId ~= p.id then
                    StartPreload.start()
                    print("[CountrySelect] 换图未切到目标，保持原页")
                    return
                end
                -- ⚠️ 2026-10-21：3D 层是单例，换包后尺寸/位图全变了 → 必须拆除重建，
                --   否则地图空白。重建交给下面的 CountrySelect.show（它会重新 ensure）。
                do
                    local ok, MapLayer = pcall(require, "map.MapLayer")
                    if ok and MapLayer and MapLayer.destroy then
                        MapLayer.destroy()
                        print("[CountrySelect] 换包 → 已拆除旧 3D 层")
                    end
                end
                -- 重建这一页（带 _skipShotHooks：离屏钩子只在首次建页时跑，
                -- 否则 SHOT_CLICK 会在重建后又点一次 → 死循环）
                local opts2 = {}
                for k, v in pairs(opts) do opts2[k] = v end
                opts2._skipShotHooks = true
                CountrySelect.show(opts2)
            end,
            children = {
                UI.Panel {
                    width = "100%", height = "100%",
                    justifyContent = "center", alignItems = "center",
                    children = {
                        UI.Label { text = p.name, fontSize = 14, fontFamily = "gufeng",
                                   fontWeight = "bold",
                                   fontColor = locked and { 116, 106, 96, 190 }
                                       or (isActive and { 248, 226, 170, 255 }
                                           or { 214, 202, 178, 225 }) },
                    },
                },
            },
        }
    end

    -- 局内不允许换图 → 明说原因（用户要求：按钮灰掉或提示，别让玩家以为能换）
    local mapLockHint = nil
    if isSwitch then
        mapLockHint = UI.Panel {
            -- 明确高度：auto 高度按 fontSize 估得偏小，两行文字会溢出被裁（实测量出）
            width = "100%", height = 38, paddingTop = 4,
            flexDirection = "column", gap = 1,
            children = {
                UI.Label { text = "局内不能换图", fontSize = 11, fontFamily = "gufeng",
                           fontColor = { 176, 142, 96, 230 } },
                -- 文案长度受列宽限制（MAPCOL_W=150）：12 字会折行溢出，9 字刚好一行
                UI.Label { text = "会与当前世界对不上", fontSize = 10, fontFamily = "gufeng",
                           fontColor = { 130, 112, 88, 200 } },
            },
        }
    end

    local mapListCol = UI.Panel {
        width = MAPCOL_W,
        -- 必须给确定高度（height="100%"）：里面 ScrollView 是 flexGrow，
        -- 父容器尺寸不确定的话滚动区会塌成 0 高（ui.md 陷阱 9）
        height = "100%",
        flexDirection = "column",
        padding = 8,
        backgroundColor = { 20, 17, 16, 255 },
        borderRightWidth = 1, borderRightColor = { 110, 84, 56, 170 },
        children = {
            mapColTitle,
            -- 地图多了要能往下滚（2026-09-15 用户："应该是可以往下的"）
            UI.ScrollView {
                width = "100%", flexGrow = 1, flexBasis = 0,
                scrollY = true, showScrollbar = true,
                children = {
                    UI.Panel { width = "100%", gap = 6, children = mapColRows },
                },
            },
            mapLockHint,   -- 仅局内非 nil（末尾 nil 在 table 构造器里自动跳过）
        },
    }

    -- -------------------------------------------------------------------------
    -- 中栏：活地图 Widget（缩放/拖拽/点击选国） + 悬浮控件（默认全图视野）
    --   * 传入"选国用轻量 gameState"（省份归属 + 势力颜色）：
    --     点击省份时地图会以该省为锚点【高亮其所属国家的全部领土】
    --   * 点选不移动镜头（符合主流做法：EU4/CK3/AoH3 点选均不聚焦）
    -- -------------------------------------------------------------------------
    -- 切换模式：借当前局的省份/势力表，但**不借**玩家与地图模式 ——
    --   ① playerFactionId 传 nil：这一页没有"我方"，免得战争/盟友模式把地图染色带进来
    --   ② mapMode 强制 political：玩家在局内可能切到了"战争"版图，选国页要中立底色
    local selectGS
    if liveGS then
        selectGS = {
            provinces       = liveGS.provinces,
            factions        = liveGS.factions,
            relations       = liveGS.relations,
            battles         = liveGS.battles,
            playerFactionId = nil,
            mapMode         = "political",
        }
    else
        selectGS = { provinces = {}, factions = {}, playerFactionId = nil }
        for _, f in ipairs(Factions.data or {}) do
            if f.provinces and #f.provinces > 0 then
                -- ⚠️ capitalId 必须带上（2026-10-22）：国名定位优先用首都省，
                --   不带的话选国页会退到"离重心最近的省中心"，和局内位置不一致。
                selectGS.factions[f.id] = {
                    id = f.id, name = f.name, color = f.color, capitalId = f.capitalId,
                }
                for _, pid in ipairs(f.provinces) do
                    selectGS.provinces[pid] = { ownerId = f.id }
                end
            end
        end
    end

    -- factionSelectOnly（2026-09-18 用户）：选国页点地图**只选国家** ——
    --   整国高亮 + 右侧介绍卡；不给"再点一次钻到省"（那是游戏内才要的两段式）
    -- ⚠️ 2026-11-09：地图切回 2D 矢量（与游戏内一致，改 main.lua 的 USE_SHADER_MAP 时这里同步）。
    --   2D 自己画满整块地图，容器用不透明深色底即可。
    local USE_SHADER_MAP = true
    local shaderRenderer = nil
    if USE_SHADER_MAP then
    do
        local ok, MapLayer = pcall(require, "map.MapLayer")
        if ok and MapLayer then
            local colorFn, keyFn, occFn = MapLayer.makePoliticalFns(selectGS)
            local ok2, sr = pcall(MapLayer.ensure, colorFn, keyFn, occFn)
            if ok2 and sr and not sr.failed then
                shaderRenderer = sr
                MapLayer.enable()
                print("[CountrySelect] 地图走 3D shader 路线")
                -- 2026-12-06：与游戏内一致 —— 关像素省界，交给 VectorBorderOverlay 画矢量线
                if sr.forceProvinceBorder then sr:forceProvinceBorder(false) end
                -- 🔴 2026-11-30：选国页原来**从不应用**条纹/占领样式设置，
                --   只有 main.lua 进游戏后才会应用。结果是在选国页改这两项，
                --   地图不会变（用户要的"改了要能起作用"）。
                local okMR, MR = pcall(require, "map.MapRenderer")
                if okMR and MR then
                    if MR.ApplyStripeSettings then MR.ApplyStripeSettings(_G.CS_SETTINGS) end
                    if MR.ApplyOccStyle then MR.ApplyOccStyle(_G.CS_SETTINGS) end
                    if sr.setStripeStyle and MR.stripePeriodFor then
                        sr:setStripeStyle(MR.stripePeriodFor(tonumber(settings.stripeWidth) or 2),
                            tonumber(settings.stripeScope) == 1)
                    end
                end
            else
                -- 🔴 2026-11-18：把 pcall 吞掉的真实原因打出来。
                --   原来只打印"创建失败"，日志里查不到任何线索
                --   （真机 11-11 四次反馈都是这条，只能看到失败、看不到为什么）。
                print("[CountrySelect] ⚠️ 3D 地图层创建失败 → 回退 2D")
                print("[CountrySelect]    原因：" .. tostring(sr))
            end
        end
    end
    else
        print("[CountrySelect] 地图走 2D 矢量路线")
    end

    mapWidget = MapRenderer.create(selectGS, shaderRenderer, {
        factionSelectOnly = true,
        onSyncViewport = function(x, y, w, h)
            local MapLayer = require("map.MapLayer")
            MapLayer.syncRect(x, y, w, h)
        end,
    })
    mapWidget.onProvinceClick = function(provId)
        -- 粒度日志（2026-09-18）：此刻地图刚设完选择、还没被下面的"
        --   同国再点 = 收起卡片"清掉 —— 查"选国页是不是真的只按国家选"就看这里。
        --   带上国家名：反复点同一个国家的两块地，粒度应恒为 faction（不钻省）
        local fidLog = provId and factionIdByProvince(provId) or nil
        local fLog = fidLog and factionById(fidLog)
        print(string.format("[CountrySelect] 地图点击：省=%s ｜ 粒度=%s ｜ 国家=%s",
            tostring(provId), tostring(mapWidget.selectionLevel_),
            tostring(fLog and fLog.name or "无")))
        selectById(provId)
    end

    local mapOverlay = {
        UI.Panel {
            position = "absolute", left = 8, bottom = 8,
            backgroundColor = { 10, 10, 14, 170 }, borderRadius = 6,
            paddingLeft = 8, paddingRight = 8, paddingTop = 4, paddingBottom = 4,
            children = {
                -- 底栏那句「选中国家，再点开始」搬到这里了（2026-09-15）：
                --   底栏加了「设置」之后一共 5 个按钮，800 宽下再塞提示会把按钮挤出去。
                --   地图这条本来就在，合并成一条更省地方。
                -- ⚠️ 别加 maxWidth + whiteSpace="normal" 想让它换行 —— 实测那样整条会**高度算成 0、
                --    直接不显示**。改成单行 + 把文案压短到放得下（详情卡左边缘之前）。
                UI.Label { text = "点国家看介绍 · 再点收起 · 滚轮/双指缩放 · 选中国家后点「"
                            .. (isSwitch and "切换" or "开始") .. "」",
                           fontSize = 10, fontColor = { 235, 225, 200, 175 } },
            },
        },
        -- 「全图」按钮已删（2026-09-12 用户要求）：开局本就是全图视野，
        -- 想拉回全图用双指捏合/滚轮缩小即可
    }

    -- 地图容器：给不透明深色（地图 widget 万一没铺满，四周也不会透出白底）
    -- ⚠️ 2026-10-21：3D shader 模式下必须**透明** —— 不透明底会盖住 3D 地图层。
    --   非 3D（回退 2D）时保留深色，防透白底。
    local mapPanel = UI.Panel { flexGrow = 1, borderRadius = 0,
                                backgroundColor = shaderRenderer and { 12, 18, 30, 0 }
                                    or { 12, 18, 30, 255 },
                                children = { mapWidget } }
    for _, w in ipairs(mapOverlay) do
        mapPanel:AddChild(w)
    end

    -- -------------------------------------------------------------------------
    -- 右栏：国家详情卡（照 AoH3 参考图：红标题条 / 旗帜+人物 / 属性 / 数值 / 外交）
    -- 所有图标位置 = 空槽预留（后续生成图标后替换）
    -- -------------------------------------------------------------------------
    titleLabel = UI.Label { text = "-", fontSize = 16, fontFamily = "gufeng",
                            fontWeight = "bold", fontColor = { 245, 220, 150, 255 } }
    emblemDot = UI.Panel { width = 16, height = 16, borderRadius = 4,
                           backgroundColor = { 150, 150, 150, 255 } }

    -- 空白占位槽（旗帜 / 人物）
    local function emptySlot(capText, slotH)
        return UI.Panel {
            flexGrow = 1, flexBasis = 0, height = slotH,
            backgroundColor = { 32, 28, 30, 225 },
            borderWidth = 1, borderColor = { 100, 88, 70, 150 },
            borderRadius = 6,
            justifyContent = "center", alignItems = "center",
            children = {
                UI.Label { text = capText, fontSize = 10, fontColor = { 150, 140, 125, 150 } },
            },
        }
    end

    --- 旗帜位（2026-09-17）：**真正的旗子** —— 牙旗素材（纯白）染势力色 + 国名首字
    ---   用户："国家领土是什么颜色就用什么颜色的旗帜，然后再加个名字" → 现在直接用旗素材
    ---@type Widget
    local flagSlot = (function()
        infoFlagInner = UI.Panel { justifyContent = "center", alignItems = "center" }
        infoFlagPanel = UI.Panel {
            flexGrow = 1, flexBasis = 0, height = 96,
            backgroundColor = { 30, 27, 30, 225 },
            borderRadius = 6,
            borderWidth = 1, borderColor = { 100, 88, 70, 190 },
            justifyContent = "center", alignItems = "center",
            children = { infoFlagInner },
        }
        return infoFlagPanel
    end)()

    -- 属性列（值 + 小标签）
    --   2026-09-16：原来值上面还有个 20px 的**空图标槽**（等以后填图标），
    --   用户看到一排空方块以为界面坏了 → 去掉；将来真有图标再加回来
    local function infoCol(capText, valueLabel)
        return UI.Panel {
            flexGrow = 1, flexBasis = 0,
            flexDirection = "column", alignItems = "center", gap = 3,
            children = {
                valueLabel,
                UI.Label { text = capText, fontSize = 10, fontColor = { 155, 145, 130, 175 } },
            },
        }
    end

    infoPolityLabel = UI.Label { text = "-", fontSize = 12, fontWeight = "bold", fontColor = { 232, 222, 206, 240 } }
    infoFaithLabel  = UI.Label { text = "-", fontSize = 12, fontWeight = "bold", fontColor = { 232, 222, 206, 240 } }
    infoLeaderLabel = UI.Label { text = "-", fontSize = 12, fontWeight = "bold", fontColor = { 200, 188, 170, 225 } }

    -- 数值列（大数字 + 小标签）
    local function statCol(capText, valueLabel)
        return UI.Panel {
            flexGrow = 1, flexBasis = 0,
            flexDirection = "column", alignItems = "center", gap = 3,
            children = {
                valueLabel,
                UI.Label { text = capText, fontSize = 10, fontColor = { 155, 145, 130, 175 } },
            },
        }
    end

    infoProvLabel = UI.Label { text = "-", fontSize = 17, fontWeight = "bold", fontColor = { 238, 230, 214, 245 } }
    infoArmyLabel = UI.Label { text = "-", fontSize = 17, fontWeight = "bold", fontColor = { 226, 132, 118, 245 } }
    infoGoldLabel = UI.Label { text = "-", fontSize = 17, fontWeight = "bold", fontColor = { 242, 202, 92, 245 } }
    infoFoodLabel = UI.Label { text = "-", fontSize = 17, fontWeight = "bold", fontColor = { 150, 204, 126, 245 } }

    -- 2026-09-17 删：infoPersonaLabel / infoDescLabel（倾向与评语不再展示）

    local divider = UI.Panel { width = "100%", height = 1, backgroundColor = { 96, 86, 70, 110 } }

    infoCard = UI.Panel {
        -- 悬浮在地图之上（absolute：出现/隐藏不挤压地图、不改变地图视口）
        position = "absolute",
        -- top 10 → 66（2026-09-15）：右上角现在是设置按钮（top 8 + 高 50 = 到 58），
        -- 卡片从 66 起，正好让开，不会被按钮压住
        -- 2026-09-16：去掉 bottom（原来拉到贴底，是为给"外交"占位块留地方）；
        --   现在按**内容高度**悬浮，底下不再是一大片空
        right = 10, top = 66,
        width = RIGHT_W,
        backgroundColor = { 22, 19, 22, 240 },
        borderWidth = 1, borderColor = { 120, 92, 60, 190 },
        borderRadius = 10, padding = 10,
        flexDirection = "column", alignItems = "center", gap = 8,
        children = {
            -- 顶部标题条（酒红）：色块 + 国名
            UI.Panel {
                width = "100%", height = 36, borderRadius = 8,
                backgroundColor = { 96, 26, 32, 255 },
                flexDirection = "row", alignItems = "center", justifyContent = "center", gap = 8,
                children = { emblemDot, titleLabel },
            },
            -- 旗帜位（**势力色 + 国名**）/ 人物位（仍是待填占位）
            UI.Panel {
                flexDirection = "row", gap = 6, width = "100%",
                children = { flagSlot, emptySlot("人物", 96) },
            },
            -- 政体 / 信仰 / 领袖（图标位预留）
            UI.Panel {
                flexDirection = "row", width = "100%",
                children = {
                    infoCol("政体", infoPolityLabel),
                    infoCol("信仰", infoFaithLabel),
                    infoCol("领袖", infoLeaderLabel),
                },
            },
            divider,
            -- 国势四数值（图标位预留）
            UI.Panel {
                flexDirection = "row", width = "100%", paddingTop = 2, paddingBottom = 2,
                children = {
                    statCol("省份", infoProvLabel),
                    statCol("兵员", infoArmyLabel),
                    statCol("金", infoGoldLabel),
                    statCol("粮", infoFoodLabel),
                },
            },
            divider,
            -- 2026-09-17 删：原来这里显示「倾向：守成 / 稳守基业，徐图进取。」
            --   用户："这个倾向在哪里能看到？还是说只是背景？别的游戏没有这些，要不要把它去除？
            --   这个国家怎么样只是靠他们的君王，所以我觉得这个没用，评价也不要有"
            --   → AI 倾向本身**照旧在数据里生效**（AIManager 用它决定宣战/求和概率），
            --     只是不再在选国页展示 —— 玩家不需要看到 AI 的内部参数。
            --   （原来的「难度」星级更早就删掉了。）
            -- 2026-09-16 删：原来这里有个「外交」占位块（3 个空图标槽 + 一行 "———"），
            --   用户看到那 3 个空格子问"为什么会出现这种情况" —— 它是**画着等以后填图标**的
            --   预留位，从来没填过；而外交操作现在已经有了正经入口（局内「外交」面板 +
            --   国交行动），选国页不需要再占一块。
            --   ⚠️ 教训：预留位要画出**可见的说明**（或干脆先不放），别让人以为界面坏了。
        },
    }
    infoCard:Hide()   -- 默认隐藏：点国家区块才出现

    -- -------------------------------------------------------------------------
    -- 底部栏（返回 / 提示 / 开始；无旗条、无"创建文明"）
    -- -------------------------------------------------------------------------
    local backBtn = UI.Button {
        id = "csBackBtn",
        -- 140 → 110（2026-09-15）：底栏左侧新增「随机角色」「观察」，一行要塞 4 个按钮
        width = 110, height = 36,
        backgroundColor = { 62, 34, 34, 235 },
        hoverBackgroundColor = { 96, 46, 42, 245 },
        pressedBackgroundColor = { 46, 24, 24, 245 },
        borderRadius = 8,
        onClick = function()
            if not leavePage() then return end
            if opts.onBack then opts.onBack() end
        end,
        children = {
            UI.Panel { width = "100%", height = "100%", justifyContent = "center",
                       alignItems = "center",
                       children = { UI.Label { text = "‹返回", fontSize = 14, fontFamily = "gufeng",
                            fontWeight = "bold", fontColor = { 238, 222, 190, 235 } } } },
        },
    }

    startBtn = UI.Button {
        id = "csStartBtn",
        -- 210 → 190：底栏现在有 4 个按钮 + 提示语，给它们让点位置（800 宽也只是刚够）
        width = 190, height = 46,
        backgroundColor = { 148, 44, 44, 250 },
        hoverBackgroundColor = { 178, 56, 52, 252 },
        pressedBackgroundColor = { 120, 34, 36, 252 },
        borderRadius = 8,
        onClick = function()
            if not pageCurrent() then return end
            if selected and opts.onStart then
                -- 携带当前镜头视角开局（进入游戏后继承，不跳回全图）
                local camState = nil
                if mapWidget then
                    camState = {
                        camX = mapWidget.camX,
                        camY = mapWidget.camY,
                        zoom = mapWidget.zoom,
                    }
                end
                submit(function() opts.onStart(selected.id, settings, camState) end)
            end
        end,
        children = {
            UI.Panel { width = "100%", height = "100%", justifyContent = "center",
                       alignItems = "center",
                       children = { UI.Label { text = isSwitch and "切　换" or "开　始",
                            fontSize = 19, fontFamily = "gufeng",
                            fontWeight = "bold", fontColor = { 248, 226, 170, 255 } } } },
        },
    }

    -- -------------------------------------------------------------------------
    -- 左下两个按钮（照 CK3 参考图的位置）：「随机角色」「观察」
    --   随机角色 = 随便挑一个**选中**（不直接进场，还能反悔 —— 用户明确要求"然后还能点切换"）
    --   观察     = 看海（playerFactionId = nil）；没给 onSpectate 回调就不显示
    -- -------------------------------------------------------------------------
    ---@param w number|nil 宽度（默认 112）
    local function smallBtn(id, text, onClick, w)
        return UI.Button {
            id = id,            -- 给离屏 SHOT_CLICK 用
            -- 96 → 112：实测「随机角色」4 个字在 96 宽里会折成两行
            --（照截图量：3 字的「观察」占约 60px ≈ 20px/字，4 字要 80px + 内边距）
            width = w or 112, height = 36,
            backgroundColor = { 52, 42, 30, 235 },
            hoverBackgroundColor = { 92, 74, 48, 245 },
            pressedBackgroundColor = { 40, 32, 24, 245 },
            borderWidth = 1, borderColor = { 128, 100, 64, 190 },
            borderRadius = 8,
            onClick = function(self)
                if pageCurrent() then onClick(self) end
            end,
            children = {
                UI.Panel { width = "100%", height = "100%", justifyContent = "center",
                           alignItems = "center",
                           children = { UI.Label { text = text, fontSize = 14, fontFamily = "gufeng",
                                fontWeight = "bold", fontColor = { 238, 222, 190, 235 } } } },
            },
        }
    end

    local randomBtn = smallBtn("csRandomBtn", "随机角色", function()
        local pool = listFactions()
        if #pool == 0 then return end
        local f = pool[math.random(1, #pool)]
        select(f)
        -- select() 只管详情卡；整国高亮得让地图自己来（focusProvince 顺带把镜头带过去）
        if mapWidget and f.provinces and f.provinces[1] then
            mapWidget:focusProvince(f.provinces[1])
        end
        print("[CountrySelect] 随机角色 → " .. tostring(f.name) .. "(id=" .. tostring(f.id) .. ")")
    end)

    local spectateBtn = opts.onSpectate and smallBtn("csSpectateBtn", "观　察", function()
        -- 和「开始 / 切换」一样，带上当前镜头视角（不然进游戏会跳回全图）
        local camState = nil
        if mapWidget then
            camState = { camX = mapWidget.camX, camY = mapWidget.camY, zoom = mapWidget.zoom }
        end
        if opts.onSpectate then submit(function() opts.onSpectate(camState) end) end
    end) or nil

    -- 侠客开局（2026-10-24）：不选国家，以"布衣之身"入世。
    --   和「观察」的区别：观察 = 完全不扮演人；侠客 = 扮演一个无国籍人物。
    --   没给 onWanderer 回调就不显示（切换国家时不需要这个入口）。
    --   2026-11-14：**人物模组关闭时整个按钮不出现** ——
    --     游侠依赖人物系统（要 CharacterSystem.recruitGuest 等），
    --     没有人物就没有侠客这个玩法，不该让玩家选完再降级。
    local peopleOn = true
    do
        local okF, Features = pcall(require, "core.Features")
        if okF and type(Features) == "table" and type(Features.on) == "function" then
            peopleOn = Features.on("people")
        end
    end
    local wandererBtn = (opts.onWanderer and peopleOn)
        and smallBtn("csWandererBtn", "布衣入世", function()
            local camState = nil
            if mapWidget then
                camState = { camX = mapWidget.camX, camY = mapWidget.camY, zoom = mapWidget.zoom }
            end
            if opts.onWanderer then submit(function() opts.onWanderer(camState) end) end
        end, 124) or nil

    -- 设置按钮（2026-09-15 再改）：
    --   ① 从**右上角**搬到**下边栏**（用户："一样放到下边去"）
    --   ② 从三横线图标改成**写着「设置」两个字**（用户："给他名字就是设置"）
    --   原来那个 ☰ 图标按钮整个删掉了 —— 图标认不出来是干嘛的，用户也这么说
    local settingsBtn = smallBtn("csSettingsBtn", "设置", function()
        if not settingsHolder then return end
        -- 设置面板和国家详情卡都在右半边，会打架 → 开一个就收起另一个
        if settingsHolder:IsVisible() then
            settingsHolder:Hide()
            if selected then showCard(true) end   -- 关设置 → 国家卡回来
        else
            -- 🔴 2026-11-30：打开时先按当前设置同步一次渲染层，再重建页面。
            --   设置行建得比地图早（地图在下方才创建），那时 ApplyOccStyle 还没跑，
            --   检测行会读到默认值 → 误报"未生效"。
            --   这里主动补一次下发，保证"界面值"与"渲染层当前值"同源。
            for _, k in ipairs({ "stripeWidth", "stripeScope", "occStyle" }) do
                applyRuntimeSetting(k, tonumber(settings[k]) or 1)
            end
            buildPage()
            settingsHolder:Show()
            showCard(false)                      -- 开设置 → 给设置让位
        end
    end, 84)

    -- 底栏（2026-09-16 用户改序）：**返回放最左下角**，接着 设置 → 随机角色 → 观察，
    --   右端仍是「开始」；中间用弹性空格顶开
    -- 用 append 拼而不是表构造器：spectateBtn 可能为 nil，写成 {a, nil, b} 会留空洞，
    -- 而 ipairs 遇到空洞就停 —— 后面的按钮会整排消失。
    ---@type Widget[]
    local footerChildren = { backBtn, settingsBtn }   -- 显式声明元素类型：不写会被推断成 Button?[]，塞 Panel 就报错
    footerChildren[#footerChildren + 1] = randomBtn
    if spectateBtn then footerChildren[#footerChildren + 1] = spectateBtn end
    if wandererBtn then footerChildren[#footerChildren + 1] = wandererBtn end
    footerChildren[#footerChildren + 1] = UI.Panel { flexGrow = 1 }
    footerChildren[#footerChildren + 1] = startBtn

    -- 🔴 2026-11-23（用户："最下面那一块…还是没变"）：
    --   footer 原来**没有 backgroundColor** → 透明 → 露出渲染器清屏色（纯黑）。
    --   3D 模式下根面板是透明的，所以底栏必须自己铺实底，否则屏幕底部一条黑边。
    --   颜色与主菜单底栏一致（深棕 22,18,16），和 moduleBar 呼应。
    local footer = UI.Panel {
        width = "100%", height = 60,
        flexDirection = "row", alignItems = "center", gap = 10,
        backgroundColor = { 22, 18, 16, 255 },
        borderTopWidth = 1, borderTopColor = { 110, 84, 56, 170 },
        paddingTop = 7, paddingBottom = 7, paddingLeft = 10, paddingRight = 10,
        children = footerChildren,
    }

    -- 根面板底：3D 模式透明（否则盖住 3D 地图层）；2D 模式铺深色防手机透白底。
    --   历史：2026-09-13 因 3D 废弃改成不透明；2026-10-21 3D 复活 → 按模式区分。
    local root = UI.Panel {
        width = "100%", height = "100%",
        backgroundColor = shaderRenderer and { 16, 14, 12, 0 } or { 16, 14, 12, 255 },
        flexDirection = "column",
        children = {
            -- 上边那排：地图模组（2026-09-15 新增，照 CK3 的剧本分组那一排）
            moduleBar,
            -- 主体：地图名（左一列） | 地图（右侧全宽；详情卡悬浮其上、不挤压地图）
            UI.Panel {
                width = "100%", flexGrow = 1, flexBasis = 0,
                flexDirection = "row", gap = 0,
                padding = 0,
                children = { mapListCol, mapPanel },
            },
            footer,          -- 含「设置」按钮（2026-09-15 从右上角搬下来）
            infoCard,        -- 悬浮层：点国家出现、再点收起
            settingsHolder,  -- 弹层：从右下角长出（贴着底栏）
        },
    }

    -- 初始：未选中任何国家（默认全图视野，不聚焦）
    setStartEnabled(false)

    pageRoot = root
    root.Update = function() recoverSubmission() end
    UI.SetRoot(root)
    if not isSwitch then StartPreload.start() end -- 只排队；下一Update才读取配置/下载/后台提交。

    -- 离屏测试钩子（放在页面建完之后，否则详情卡的控件还没建）：
    --   SHOT_SELECT=<势力id>  自动选中该国 → 画出国家外轮廓
    --   SHOT_ZOOM=<倍率>      设定初始倍率
    -- 用途：截图验证"金边是否贴合底图黑线"
    -- 离屏钩子只在**首次建页**时跑：换地图会把这一页重建一遍（见地图行的 onClick），
    -- 重建时若还跑一次，SHOT_CLICK 就会再点一下 → 再换图 → 死循环。
    if not opts._skipShotHooks then
        -- ⚠️ SHOT_SELECT 被 main.lua 复用成"入口=选国页"的分发开关了，两者会打架：
        --    在**局内**打开切换页时再传 SHOT_SELECT，entry 会被判成 "select"，
        --    结果是"又开了一局新的"而不是"打开切换页"。所以局内这条链路用 SHOT_PAGE_SELECT。
        local shotSel = os.getenv and tonumber(os.getenv("SHOT_PAGE_SELECT")
            or os.getenv("SHOT_SELECT") or "")
        local shotZoom = os.getenv and tonumber(os.getenv("SHOT_ZOOM") or "")
        if shotSel then
            -- 走 listFactions()：切换模式下要按"当前这局活着的势力"找，静态表在那是错的
            for _, f in ipairs(listFactions()) do
                if f.id == shotSel and f.provinces and f.provinces[1] then
                    selectById(f.provinces[1])
                    -- 有倍率就把镜头对到该国，否则停在默认全图视野
                    if shotZoom and mapWidget.focusProvince then
                        mapWidget:focusProvince(f.provinces[1], shotZoom)
                    end
                    print("[CountrySelect] SHOT_SELECT 自动选中势力 " .. tostring(shotSel))
                    break
                end
            end
        elseif shotZoom then
            mapWidget.zoom = shotZoom
            mapWidget.targetZoom = shotZoom
        end
        if shotZoom then
            print("[CountrySelect] SHOT_ZOOM=" .. tostring(shotZoom))
        end

        -- SHOT_CLICK=<控件id> → 点一下本页某个按钮
        --   （离屏验证"随机角色/观察/切换"这些按钮真的能点出效果，而不是只看它在不在）
        local shotClick = os.getenv and os.getenv("SHOT_CLICK")
        if shotClick and UI.FindById then
            local w = UI.FindById(shotClick)
            if w and w.OnClick then
                w:OnClick(nil)
                print("[CountrySelect] SHOT_CLICK=" .. shotClick .. " 已点击")
            else
                print("[CountrySelect] ⚠️ SHOT_CLICK 找不到控件 " .. tostring(shotClick))
            end
        end

        -- SHOT_MAPCLICK=nil|<省id> → 模拟"在地图上点了一下"，走的是**地图的真实回调**
        --   （MapRenderer 点海洋/废土时就是调 onProvinceClick(nil)）
        --   用途：验证"点空白 → 取消选中 + 右边介绍卡收起"
        local mapClick = os.getenv and os.getenv("SHOT_MAPCLICK")
        if mapClick and mapWidget and mapWidget.onProvinceClick then
            local pid = (mapClick == "nil") and nil or tonumber(mapClick)
            print("[CountrySelect] SHOT_MAPCLICK=" .. mapClick .. "（模拟地图点击）")
            mapWidget.onProvinceClick(pid)
        end
    end
end

return CountrySelect
