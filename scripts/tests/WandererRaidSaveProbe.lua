-- 侠客5C存读档专项：真实main→collect→cjson→ContinueGame连续两次，不预清侠客或时间监听。
-- 统一官方构建后运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/WandererRaidSaveProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
-- 只造内存战后fixture，不写真实存档槽；不替代Raid战斗/UI专项。
local GS = require("core.GameState")
local W = require("systems.WandererSystem")
local CS = require("systems.CharacterSystem")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
local Save = require("save.SaveManager")
local Host = require("systems.WandererHost")
local Raid = require("systems.WandererRaid")
require("main")
local gameStart = Start
local frames, done = 0, false
local passed, failed = 0, 0

local function check(name, condition)
    if condition then passed = passed + 1 else failed = failed + 1 end
    print("[RaidSave] " .. (condition and "PASS " or "FAIL ") .. name)
end

local function copy(value) return cjson.decode(cjson.encode(value)) end

-- 比表结构而非JSON对象键顺序，输入中函数只比较同一个引用。
local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for key, value in pairs(a) do if not same(value, b[key]) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local function near(a, b)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) < 0.000001
end

local function countId(gs, id)
    local count = 0
    for _, c in ipairs(gs.wanderers or {}) do if c.id == id then count = count + 1 end end
    for _, f in pairs(gs.factions or {}) do
        for _, c in ipairs(f.characters or {}) do if c.id == id then count = count + 1 end end
        for _, c in ipairs(f.consorts or {}) do if c.id == id then count = count + 1 end end
    end
    return count
end

-- 仅读槽字节，连save/load/listSlots都不调用，避免旧档迁移。
local function slots()
    local out = {}
    local paths = { "save.json", "save_last.txt", "saves/legacy_migrated.flag" }
    for i = 1, 10 do paths[#paths + 1] = "saves/slot_" .. i .. ".json" end
    for _, path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local file = File(path, FILE_READ)
            assert(file and file:IsOpen(), "无法读取槽快照 " .. path)
            out[path] = file:ReadString()
            file:Close()
            file:Dispose()
        else out[path] = false end
    end
    return out
end

local function copyAndReplaceRules()
    local previousNext = CS._nextId
    local npc = { id = 9, name = "正规人物" }
    local gs = { factions = { [1] = { characters = { npc }, consorts = {} } },
        familyState = { deceased = { ["42"] = { id = 42, alive = false } } },
        wanderers = { { id = 8000 } }, _charIndex = { [9] = npc } }
    local personal = { gold = 12.5, history = { { text = "旧战" } },
        host = { light_inf = 0.63 }, raidLastDay = -277199,
        raidLastReport = { won = true, losses = { attacker = 37 } } }
    local rec = { id = "42", name = "先到者", personal = personal, traits = { "勇敢", { note = "嵌套" } } }
    local input = { rec, { id = 42, name = "重复" }, { id = 9, name = "撞NPC" },
        { id = 0 }, { id = -2 }, { id = 1.5 }, { id = "坏ID" } }
    local before = copy(input)
    CS._nextId = 1
    W.restore(gs, input)
    check("restore替换前局、数字/字符串ID去重并拒非法与NPC冲突", #gs.wanderers == 1
        and gs.wanderers[1].id == 42 and gs.wanderers[1].name == "先到者")
    check("谱系副本不误删侠客，正规NPC索引不被污染", gs._charIndex[9] == npc
        and gs.factions[1].characters[1] == npc)
    local restored = gs.wanderers[1]
    check("restore保留完整personal和traits", same(restored.personal, personal) and same(restored.traits, rec.traits))
    restored.personal.raidLastReport.losses.attacker = 1
    restored.personal.host.light_inf = 1
    restored.traits[2].note = "变更"
    check("修改恢复结果不改输入嵌套表", same(input, before))
    local snapshot = W.capture(gs)
    local first = assert(snapshot[1], "capture未包含侠客")
    restored.personal.history[1].text = "运行态变更"
    restored.traits[2].note = "再次变更"
    check("capture快照不沿运行态变化", first.personal.history[1].text == "旧战"
        and first.traits[2].note == "变更")
    first.personal.host.light_inf = 0.01
    check("修改capture不反写运行态", restored.personal.host.light_inf == 1)
    W.restore(gs, input)
    W.restore(gs, input)
    check("直接连续restore也不追加", #gs.wanderers == 1 and same(input, before))
    check("restore推进ID避免下一名撞旧人", CS._nextId > 42)
    -- 快照只带普通数据，函数/元表/循环/无限数不穿过持久边界。
    restored = gs.wanderers[1]
    restored.personal.callback = function() end
    restored.personal.infinite = math.huge
    restored.personal.loop = restored.personal
    setmetatable(restored.traits, { __index = { injected = true } })
    local pure = assert(W.capture(gs)[1], "纯数据capture丢失侠客")
    check("纯数据复制过滤函数/循环/非有限数及元表", pure.personal.callback == nil
        and pure.personal.loop == nil and pure.personal.infinite == nil and getmetatable(pure.traits) == nil)
    W.restore(gs, nil)
    check("旧档缺侠客清空", #gs.wanderers == 0)
    gs.wanderers = { { id = 7000 } }
    W.restore(gs, {})
    check("空侠客名单清空", #gs.wanderers == 0)
    CS._nextId = math.max(previousNext or 1, CS._nextId)
end

local function run()
    Time.pause()
    local slotBefore = slots()
    copyAndReplaceRules()
    local pid, fid = 0, 0
    for id, p in pairs(GS.provinces or {}) do
        local f = p.ownerId and GS.factions[p.ownerId]
        if not p.isOcean and not p.isWasteland and f and f.alive ~= false then pid, fid = id, p.ownerId; break end
    end
    assert(pid > 0 and fid > 0, "真实新局缺有主陆地")
    ---@type table
    local c = W.create(GS, { name = "存档侠客", provinceId = pid, gold = 4000.25 })
    local other = W.create(GS, { name = "另一侠客", provinceId = pid })
    local id, otherId = c.id, other.id
    assert(Context.bind(GS, id), "无法绑定真实侠客")
    local day = Raid.nowDay()
    local lastDay = day - 2
    c.personal.host = { light_inf = 0.63 }
    c.personal.hostMorale = 67
    c.personal.goods = { food = 17, gold = 3 }
    c.personal.goodsCost = { food = { qty = 17, total = 4.25, fromPid = pid },
        gold = { qty = 3, total = 2.5, fromPid = pid } }
    c.personal.raidLastDay = lastDay
    c.personal.raidLastReport = { day = lastDay, provinceId = pid, factionId = fid,
        won = true, chance = 0.63, attBefore = 100, defBefore = 80,
        attLoss = 37, defLoss = 24, gold = 11.25, food = 5, goldLost = 0,
        notes = { "战后残兵", { integerMen = 63 } } }
    c.personal.history = { { text = "劫掠战后", day = lastDay } }
    c.traits = { "勇敢", "勤勉" }
    local p, f = GS.provinces[pid], GS.factions[fid]
    p.raidLastDay = lastDay
    p.garrison, p.morale, p.stability, p.mood = 56, 73, 39, 44
    f.wantedWanderers = { [id] = true, [tostring(otherId)] = true,
        [0] = true, [-4] = true, [1.25] = true, bad = true, [987654] = false }
    local npcId = f.leaderId or (f.characters[1] and f.characters[1].id)
    assert(npcId and CS.getById(GS, npcId), "真实局缺NPC索引")
    local expectedPersonal, expectedTraits = copy(c.personal), copy(c.traits)
    local expectedPersonWait = Raid.remainingDays(lastDay, Raid.PERSON_COOLDOWN_DAYS)
    local expectedProvinceWait = Raid.remainingDays(lastDay, Raid.PROVINCE_COOLDOWN_DAYS)
    local snapshot = Save.collect(GS, Time.getState())
    local wanted = snapshot.factions[tostring(fid)].wantedWanderers
    check("collect通缉仅字符串正整数键→true", same(wanted, { [tostring(id)] = true, [tostring(otherId)] = true }))
    check("collect省冷却保存负日序不截0", snapshot.provinceStates[tostring(pid)].raidLastDay == lastDay and lastDay < 0)
    local data = copy(snapshot)
    local inputBefore = copy(data)
    local regularMonth = 0
    Time.on("month", function() regularMonth = regularMonth + 1 end)
    -- 两次读完全相同的JSON结果，不预清任何名单或监听，也不重造第二份fixture。
    for round = 1, 2 do
        ContinueGame(data)
        Time.pause()
        local back = assert(W.get(GS, id), "ContinueGame后侠客丢失")
        check("读档" .. round .. "绑定原侠客ID且唯一", GS.playerCharacterId == id
            and Context.getPerson(GS) == back and GS.playerFactionId == nil and countId(GS, id) == 1
            and countId(GS, otherId) == 1 and #GS.wanderers == 2)
        check("读档" .. round .. "NPC索引仍合法", CS.getById(GS, npcId) == Context.find(GS, npcId))
        check("读档" .. round .. "personal/traits整格未丢", same(back.personal, expectedPersonal) and same(back.traits, expectedTraits))
        check("读档" .. round .. "0.63团仍63人、月饷按残兵", Host.totalOf(back) == 63
            and near(Host.upkeepTotal(back), Host.upkeepOf("light_inf") * 0.63))
        f, p = GS.factions[fid], GS.provinces[pid]
        check("读档" .. round .. "通缉恢复数字键", f.wantedWanderers[id] == true
            and f.wantedWanderers[otherId] == true and f.wantedWanderers[tostring(id)] == nil
            and f.wantedWanderers[0] == nil and f.wantedWanderers[987654] == nil)
        check("读档" .. round .. "省守军/士气/治安/民心保存", p.garrison == 56 and p.morale == 73 and p.stability == 39 and p.mood == 44)
        check("读档" .. round .. "人省冷却仍生效", p.raidLastDay == lastDay
            and Raid.remainingDays(back.personal.raidLastDay, Raid.PERSON_COOLDOWN_DAYS) == expectedPersonWait
            and Raid.remainingDays(p.raidLastDay, Raid.PROVINCE_COOLDOWN_DAYS) == expectedProvinceWait)
        check("读档" .. round .. "战报嵌套数据不变", same(back.personal.raidLastReport, expectedPersonal.raidLastReport))
        check("读档" .. round .. "整份输入未被恢复器改写", same(data, inputBefore))
        local ok, reason = W.joinFaction(GS, id, fid)
        check("读档" .. round .. "底层通缉拒投不洗白", not ok and reason:find("通缉") ~= nil
            and W.get(GS, id) == back and f.wantedWanderers[id] == true)
        local created = W.create(GS, { provinceId = pid })
        check("读档" .. round .. "新人物ID不撞侠客/NPC", created.id > id and created.id > otherId
            and countId(GS, created.id) == 1 and created.id ~= npcId)
        -- 改本轮运行态后再读同一输入，覆盖快照/恢复结果不得共享嵌套表。
        back.personal.raidLastReport.notes[2].integerMen = 1
        back.personal.goodsCost.food.total = 999
        check("读档" .. round .. "运行态改战报/成本不写输入", same(data, inputBefore))
    end
    -- 第三次恢复仅用于真实月边界结算；仍不清监听，验证两次读档没有重复发饷。
    ContinueGame(data)
    Time.pause()
    local live = assert(W.get(GS, id), "月边界恢复后侠客丢失")
    local gold, due = live.personal.gold, Host.upkeepTotal(live)
    local beforeMonth = Time.getState()
    Time.restore({ year = beforeMonth.year, month = beforeMonth.month, day = 30, hour = 23, speedIndex = 1, paused = false })
    Time.update(1)
    Time.pause()
    check("真实下月只扣一次残兵月饷", near(live.personal.gold, gold - due) and Host.totalOf(live) == 63)
    check("重复读档保留其他模块普通月监听且只触发一次", regularMonth == 1)
    check("真实月结不反写输入", same(data, inputBefore))
    -- 字符串通缉键也不能绕过底层入口，且不能因此删掉通缉。
    f = GS.factions[fid]
    f.wantedWanderers = { [tostring(id)] = true }
    local stringOk = W.joinFaction(GS, id, fid)
    check("底层兼容字符串通缉键", not stringOk and f.wantedWanderers[tostring(id)] == true)
    local invalid = copy(data)
    invalid.provinceStates[tostring(pid)].raidLastDay = "-12"
    invalid.factions[tostring(fid)].wantedWanderers = { ["1.5"] = true, ["-1"] = true, ["0"] = true, bad = true, ["88"] = false }
    ContinueGame(invalid)
    Time.pause()
    check("恢复省冷却错类型为nil、非法通缉为空", GS.provinces[pid].raidLastDay == nil
        and next(GS.factions[fid].wantedWanderers) == nil)
    local zero = copy(data)
    zero.provinceStates[tostring(pid)].raidLastDay = 0
    ContinueGame(zero)
    Time.pause()
    check("第0天是真实冷却而非nil", GS.provinces[pid].raidLastDay == 0)
    local old = copy(data)
    for _, saved in pairs(old.factions) do saved.wantedWanderers = nil end
    for _, saved in pairs(old.provinceStates) do saved.raidLastDay = nil end
    for _, saved in ipairs(old.wanderers) do saved.personal.raidLastDay, saved.personal.raidLastReport = nil, nil end
    ContinueGame(old)
    Time.pause()
    local legacy = assert(W.get(GS, id), "旧档仍应恢复已有侠客")
    check("旧档缺新增字段明确空局", GS.provinces[pid].raidLastDay == nil
        and next(GS.factions[fid].wantedWanderers) == nil and legacy.personal.raidLastDay == nil
        and legacy.personal.raidLastReport == nil)
    old.wanderers = nil
    old.playerCharacterId, old.playerCharacterRecord = nil, nil
    ContinueGame(old)
    Time.pause()
    check("旧档缺侠客名单不沿前局", #GS.wanderers == 0 and GS.playerCharacterId == nil)
    ContinueGame(data)
    Time.pause()
    local empty = copy(old)
    empty.wanderers = {}
    ContinueGame(empty)
    Time.pause()
    check("显式空侠客/通缉/冷却不沿前局", #GS.wanderers == 0
        and next(GS.factions[fid].wantedWanderers) == nil and GS.provinces[pid].raidLastDay == nil)
    ContinueGame(data)
    Time.pause()
    -- 直接验证真实init，再走正常StartGame造NPC，避免把读档清空当作新局通过。
    GS.init(fid)
    local clean = #GS.wanderers == 0
    for _, faction in pairs(GS.factions) do clean = clean and next(faction.wantedWanderers) == nil end
    for _, province in pairs(GS.provinces) do clean = clean and province.raidLastDay == nil end
    check("新局init清侠客及全图通缉/冷却", clean)
    StartGame(fid)
    Time.pause()
    local newNpc = GS.factions[fid].leaderId
    check("新局NPC索引仍合法", newNpc and CS.getById(GS, newNpc) == Context.find(GS, newNpc))
    check("专项不改十槽/最近槽/旧档/迁移标记", same(slots(), slotBefore))
    print(string.format("[RaidSave] 结果 PASS=%d FAIL=%d", passed, failed))
    assert(failed == 0, "侠客5C存档专项存在失败")
    print("[RaidSave] ALL PASS")
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleWandererRaidSaveProbe")
end

function HandleWandererRaidSaveProbe()
    frames = frames + 1
    if done or frames < 6 then return end
    done = true
    local ok, err = pcall(run)
    if not ok then print("[RaidSave] FAIL：" .. tostring(err)) end
    engine:Exit()
end
