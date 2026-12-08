-- 地名事件端到端验证
--   跑法：SHOT_MODE=1 <runtime> tests/PlaceEventProbe.lua -tapcode_dir=/workspace \
--         -tool_mode -graphicsheadless -nosound
--
-- 验证四件事：
--   1. 当前地图包里有多少省带地名
--   2. EventSystem.ownedProvinceIds / ownsAnyPlace 能按地名查到省（用虚构归属）
--   3. {place} 占位符能替换成真实地名
--   4. 事件表里有几条地名事件
--
-- ⚠️ 探针**不依赖开局分配**：势力归属尚未建立时（Provinces.data 的 ownerId 是 nil），
--    这里自己给 gameState.provinces 虚构一个 owner，只验逻辑是否正确。

local ran = false

local function run()
    local MapPack = require("data.MapPack")
    local Provinces = require("data.Provinces")
    local EventSystem = require("systems.EventSystem")
    local Events = require("data.Events")

    local packName = MapPack.getActive and (MapPack.getActive().name or "?") or "?"
    print("=== 地名事件探针（包：" .. packName .. "）===")

    -- 1. 统计带地名的省
    local named, firstNamed = 0, nil
    for _, p in ipairs(Provinces.data) do
        if p.name and p.name ~= "" and not p.isOcean then
            named = named + 1
            if not firstNamed then firstNamed = p end
        end
    end
    print(string.format("[1] 陆地省 %d，其中带地名 %d", #Provinces.data, named))
    if not firstNamed then
        print("!! 当前包没有任何带地名的省")
        return
    end
    print(string.format("    样本：省%d「%s」", firstNamed.id, firstNamed.name))

    -- 2. 虚构归属：把样本省给势力 1
    local FAKE_FID = 1
    local gs = { provinces = {}, factions = {}, playerFactionId = FAKE_FID }
    gs.factions[FAKE_FID] = { id = FAKE_FID, name = "测试国", alive = true }
    for _, p in ipairs(Provinces.data) do
        gs.provinces[p.id] = {
            ownerId = nil, name = p.name,
            isOcean = p.isOcean, isWasteland = p.isWasteland,
        }
    end
    gs.provinces[firstNamed.id].ownerId = FAKE_FID
    local f = gs.factions[FAKE_FID]

    local ids = EventSystem.ownedProvinceIds(gs, FAKE_FID, { firstNamed.name })
    print(string.format("[2] ownedProvinceIds(「%s」) → %d 个：%s",
        firstNamed.name, #ids, table.concat(ids, ",")))
    print(string.format("    ownsAnyPlace 命中=%s 未命中=%s",
        tostring(EventSystem.ownsAnyPlace(gs, FAKE_FID, { firstNamed.name })),
        tostring(EventSystem.ownsAnyPlace(gs, FAKE_FID, { "不存在的地名" }))))

    -- 3. {place} 占位符
    local def = Events.get("place_linzi_prosperity")
    if def then
        -- 找地图上是否有临淄；没有就用样本省的名字凑一个 places
        local linziPid
        for _, p in ipairs(Provinces.data) do
            if p.name == "临淄" then linziPid = p.id break end
        end
        local testDef = def
        if not linziPid then
            -- 当前包没有临淄 → 造一条同结构的临时事件来验占位符机制
            testDef = {
                id = "probe_place", title = "占位符验证",
                places = { firstNamed.name },
                text = "这里是{place}。",
                choices = { { text = "好", effects = {} } },
            }
            linziPid = firstNamed.id
            print("    （当前包无「临淄」，用样本地名验证占位符机制）")
        else
            gs.provinces[linziPid].ownerId = FAKE_FID
        end
        local inst = EventSystem.materialize(testDef, f, gs)
        local placed = EventSystem.firstOwnedPlace(gs, FAKE_FID, testDef.places)
        print(string.format("[3] 「%s」→ {place} = 「%s」",
            inst and inst.title or "?", tostring(placed)))
        print(string.format("    正文：%s", inst and inst.text or "nil"))

        local other = 99999
        gs.factions[other] = { id = other, name = "无地国", alive = true }
        print(string.format("    无地势力满足门槛=%s（应为 false）",
            tostring(EventSystem.ownsAnyPlace(gs, other, testDef.places))))
    else
        print("[3] !! 找不到事件 place_linzi_prosperity")
    end

    -- 4. 地名事件统计
    local n, ids2 = 0, {}
    for _, d in ipairs(Events.defs) do
        if d.places then
            n = n + 1
            ids2[#ids2 + 1] = d.id
        end
    end
    print(string.format("[4] 事件表共 %d 条，地名事件 %d 条", #Events.defs, n))
    print("    " .. table.concat(ids2, ", "))
end

function Start()
    if ran then return end
    ran = true
    SubscribeToEvent("Update", "HandleOnce")
end

function HandleOnce()
    UnsubscribeFromEvent("Update")
    -- 🔴 2026-12-03：官方事件数据已搬进「历史事件」模组（mods/100012/events.lua）。
    --   本探针不经过 main.lua，所以必须显式加载模组才能看到事件表。
    local okEvt, errEvt = pcall(require, "100012.EventSystem")
    print("[0] 加载事件模组 = " .. tostring(okEvt) .. (okEvt and "" or (" / " .. tostring(errEvt))))
    -- 先切到春秋包（本探针验证的是春秋的真实地名）
    local MapPack = require("data.MapPack")
    local okSwitch = MapPack.switchTo("chunqiu")
    print("[0] switchTo(chunqiu) = " .. tostring(okSwitch))
    local ok, err = pcall(run)
    if not ok then
        print("!! 探针异常：" .. tostring(err))
    end
    print("=== 探针结束 ===")
    engine:Exit()
end
