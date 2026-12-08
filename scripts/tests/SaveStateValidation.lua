-- 存档缺项逐项验证：真实main→collect→JSON→ContinueGame，不写玩家槽。
local GS = require("core.GameState")
local Time = require("core.TimeSystem")
local Save = require("save.SaveManager")
local Events = require("data.Events")
local EventSystem = require("systems.EventSystem")
local Modifiers = require("systems.Modifiers")
require("main")
local gameStart = Start
local frames, done, passed, failed = 0, false, 0, 0
---@type table<string, any>
local fixture = {}
---@type table<string, any>
local slotsBefore = {}
local function expect(ok, why) assert(ok, why) end
local function copy(t) return cjson.decode(cjson.encode(t)) end
local function equal(a, b, path)
    path = path or "state"
    if type(b) ~= "table" then expect(a == b, path .. " 不一致：" .. tostring(a) .. " / " .. tostring(b)); return end
    expect(type(a) == "table", path .. " 不是表")
    for k, v in pairs(b) do equal(a[k], v, path .. "." .. tostring(k)) end
    for k in pairs(a) do expect(b[k] ~= nil, path .. " 多字段 " .. tostring(k)) end
end
local function case(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then passed = passed + 1; print("[SaveState] PASS " .. name)
    else failed = failed + 1; print("[SaveState] FAIL " .. name .. "\n" .. tostring(err)) end
end
local function slots()
    local paths = { "save.json", "save_last.txt", "saves/legacy_migrated.flag" }
    for i = 1, 10 do paths[#paths + 1] = "saves/slot_" .. i .. ".json" end
    local out = {}
    for _, path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local f = File(path, FILE_READ); expect(f and f:IsOpen(), "不能只读存档 " .. path)
            out[path] = f:ReadString(); f:Dispose()
        else out[path] = false end
    end
    return out
end
local function load(data)
    ContinueGame(copy(data)) -- 不预清Time监听，不读写槽、不触发旧槽迁移。
    Time.pause()
end
local function reset() load(fixture.seed) end
local function pending()
    local out = {}
    for _, p in ipairs(EventSystem.getPendingList()) do
        local d = p.def
        out[#out + 1] = { factionId = p.factionId, id = d.id, title = d.title,
            text = d.text, speakerName = d.speakerName, once = d.once, choices = copy(d.choices) }
    end
    return out
end
local function eventCases()
    case("E01 动态提议与多条待办JSON恢复，不重新随机或执行", function()
        reset(); EventSystem.dismissAll()
        local f = GS.factions[fixture.fid]
        expect(EventSystem.forcePending("reform_proposal", f.id, f), "未生成真实变法提议")
        expect(EventSystem.forcePending("harvest_good", f.id, f), "未生成第二条事件")
        local before = pending()
        expect(before[1].text:find("{who}", 1, true) == nil, "提议未实例化")
        local saved = copy(Save.collect(GS, Time.getState()))
        local gold, food, prestige = f.gold, f.food, f.prestige
        for _ = 1, 2 do
            load(saved)
            equal(pending(), before, "待办顺序与已抽定内容")
            local live = GS.factions[fixture.fid]
            expect(live.gold == gold and live.food == food and live.prestige == prestige, "读档提前执行效果")
            equal(copy(Save.collect(GS, Time.getState())).eventState, saved.eventState, "事件再保存")
        end
        expect(EventSystem.choose(GS, 1, 2), "恢复后的静态选项不能执行")
        expect(GS.factions[fixture.fid].food == food + 120, "选项未且仅一次加粮")
        expect(#EventSystem.getPendingList() == 1, "选择误删其余待办")
    end)
    case("E02 一次性发生记录JSON保存，pick不再抽已处理事件", function()
        reset(); EventSystem.dismissAll()
        expect(EventSystem.forcePending("military_reform", fixture.fid, GS.factions[fixture.fid]), "不能强制事件")
        expect(EventSystem.choose(GS, 2), "不能选择一次性事件")
        local saved = copy(Save.collect(GS, Time.getState()))
        for _ = 1, 2 do
            load(saved)
            expect(EventSystem.firedOnce_.military_reform == true, "once记录丢失")
        end
        local rawDefs, rawRandom = Events.defs, math.random
        Events.defs = { assert(Events.get("military_reform")) }
        math.random = function() return 0 end
        local ok, err = xpcall(function()
            expect(EventSystem.pick(GS, GS.factions[fixture.fid]) == nil, "已处理once再次进入抽取池")
        end, debug.traceback)
        Events.defs, math.random = rawDefs, rawRandom; assert(ok, err)
    end)
    case("E03 缺字段旧档与明确空根清前局事件，不污染新局", function()
        reset(); EventSystem.dismissAll()
        expect(EventSystem.forcePending("harvest_good", fixture.fid, GS.factions[fixture.fid]))
        EventSystem.firedOnce_.military_reform = true
        local old = copy(fixture.seed); old.eventState = nil
        load(old)
        expect(#EventSystem.getPendingList() == 0 and next(EventSystem.firedOnce_) == nil, "旧档沿上局事件")
        EventSystem.firedOnce_.military_reform = true
        old.eventState = {}; load(old)
        expect(#EventSystem.getPendingList() == 0 and next(EventSystem.firedOnce_) == nil, "空根沿上局事件")
    end)
    case("E04 临时效果剩余期限与即时管道读档一致，不叠加", function()
        reset()
        ---@type table<number, any>
        local nations = GS.factions
        local f = nations[fixture.fid]
        local others = {}
        for fid in pairs(nations) do if fid ~= f.id then others[#others + 1] = fid end end
        local otherId = assert(tonumber(others[1]), "缺第二国家")
        EventSystem.addTempModifier(GS, f, { key = "goldIncome", op = "mul", value = -0.05, months = 3 })
        EventSystem.addTempModifier(GS, assert(GS.getFaction(otherId)), { key = "foodIncome", op = "scale", value = 1.25, months = 2 })
        local saved = copy(Save.collect(GS, Time.getState()))
        local function effect(fid, k)
            return Modifiers.applyFloat(100, "faction", k, { gameState = GS, faction = GS.factions[fid] })
        end
        local gold, food = effect(f.id, "goldIncome"), effect(otherId, "foodIncome")
        for _ = 1, 2 do
            load(saved)
            equal(GS.factions[fixture.fid].tempModifiers, f.tempModifiers, "mul期限")
            equal(assert(GS.getFaction(otherId)).tempModifiers, saved.factions[tostring(otherId)].tempModifiers, "scale期限")
            expect(effect(f.id, "goldIncome") == gold and effect(otherId, "foodIncome") == food, "恢复效果漏生效或叠加")
        end
    end)
    case("E05 两次真实恢复后自然月只扣一次期限，到期撤销", function()
        reset()
        EventSystem.addTempModifier(GS, GS.factions[fixture.fid], { key = "goldIncome", op = "mul", value = 0.125, months = 2 })
        expect(EventSystem.forcePending("harvest_good", fixture.fid, GS.factions[fixture.fid])) -- 阻止随机新事件。
        local saved = copy(Save.collect(GS, Time.getState()))
        local rawTick = EventSystem.tickTempModifiers
        local ticks, witness = 0, 0
        local function seen() witness = witness + 1 end
        Time.on("month", seen)
        EventSystem.tickTempModifiers = function(g) ticks = ticks + 1; return rawTick(g) end
        local ok, err = xpcall(function()
            load(saved); load(saved)
            for step = 1, 2 do
                local t, w = Time.getState(), witness
                ticks = 0
                Time.restore({ year = t.year, month = t.month, day = 30, hour = 23, speedIndex = 1, paused = false })
                local _, _, speed = Time.getSpeed(); Time.update(1.01 / speed); Time.pause()
                expect(ticks == 1 and witness == w + 1, "事件月结重复或外部监听丢失")
                local list = GS.factions[fixture.fid].tempModifiers or {}
                if step == 1 then expect(#list == 1 and list[1].monthsLeft == 1, "期限没只减一个月")
                else
                    expect(#list == 0, "到期记录未撤销")
                    for _, r in ipairs(Modifiers.rules_) do
                        expect(r.source ~= "event:goldIncome:" .. fixture.fid, "到期规则仍留管道")
                    end
                end
            end
        end, debug.traceback)
        EventSystem.tickTempModifiers = rawTick; Time.off("month", seen); Time.pause(); assert(ok, err)
    end)
    case("E06 旧档及新局不沿前局临时效果与事件", function()
        reset()
        EventSystem.addTempModifier(GS, GS.factions[fixture.fid], { key = "goldIncome", op = "mul", value = 0.5, months = 7 })
        local old = copy(fixture.seed); old.eventState = nil
        for _, f in pairs(old.factions) do f.tempModifiers = nil end
        load(old)
        for _, r in ipairs(Modifiers.rules_) do expect(not r.source:find("^event:"), "老档沿上局规则") end
        expect(#(GS.factions[fixture.fid].tempModifiers or {}) == 0, "老档沿上局记录")
        expect(EventSystem.forcePending("harvest_good", fixture.fid, GS.factions[fixture.fid]))
        EventSystem.firedOnce_.military_reform = true
        GS.init(fixture.fid)
        expect(#EventSystem.getPendingList() == 0 and next(EventSystem.firedOnce_) == nil, "新局沿前局待办/once")
        for _, r in ipairs(Modifiers.rules_) do expect(not r.source:find("^event:"), "新局沿前局规则") end
        reset()
    end)
    case("E07 capture纯数据无别名，失效定义/国家待办可安全跳过", function()
        reset(); EventSystem.dismissAll()
        expect(EventSystem.forcePending("harvest_good", fixture.fid, GS.factions[fixture.fid]))
        local saved = copy(Save.collect(GS, Time.getState()))
        expect(saved.eventState.pending[1].definition.cond == nil, "cond函数进入JSON")
        local p = saved.eventState.pending[1]
        local invalidDef, invalidFaction = copy(p), copy(p)
        invalidDef.eventId, invalidDef.definition.id = "missing-definition", "missing-definition"
        invalidFaction.factionId = 987654321
        saved.eventState.pending[#saved.eventState.pending + 1] = invalidDef
        saved.eventState.pending[#saved.eventState.pending + 1] = invalidFaction
        load(saved)
        expect(#EventSystem.getPendingList() == 1, "失效条目导致全部待办丢失或保留错误条目")
        local capture = Save.collect(GS, Time.getState())
        capture.eventState.pending[1].definition.text = "改快照"
        expect(EventSystem.getPending().def.text ~= "改快照", "capture污染运行时待办")
    end)
end
local function policyCases()
    case("P01 已知未实行变法资格保存，恢复不自动实行或扣款", function()
        reset()
        local Policy = require("systems.PolicySystem")
        local f = GS.factions[fixture.fid]
        f.reformsKnown, f.reforms, f.reformEffects = {}, {}, {}
        f.gold, f.prestige = 5000, 5000
        local id = assert(Policy.REFORMS[1]).id
        expect(Policy.unlockReform(GS, f.id, id), "变法不能解锁")
        local saved = copy(Save.collect(GS, Time.getState()))
        local gold, prestige = f.gold, f.prestige
        for _ = 1, 2 do
            load(saved)
            local live = GS.factions[fixture.fid]
            expect(Policy.isReformKnown(live, id), "已知变法读档丢失")
            expect(Policy.getReformState(live, id) == "active", "可实行资格未恢复")
            equal(live.reforms, {}, "已知不能自动实行")
            expect(live.gold == gold and live.prestige == prestige, "恢复重复收改革费")
        end
    end)
    case("P02 已实行和副作用原已保存，自然月只递减一次", function()
        reset()
        local Policy = require("systems.PolicySystem")
        local f = GS.factions[fixture.fid]
        local def = assert(Policy.REFORMS[1])
        f.gold, f.prestige = 5000, 5000
        f.reformsKnown, f.reforms, f.reformEffects = {}, {}, {}
        expect(Policy.unlockReform(GS, f.id, def.id))
        expect(Policy.activateReform(GS, f.id, def.id), "真实变法不能实行")
        local saved = copy(Save.collect(GS, Time.getState()))
        local goldMultiplier = Policy.getGoldModifier(f)
        for _ = 1, 2 do
            load(saved)
            local live = GS.factions[fixture.fid]
            equal(live.reforms, saved.factions[tostring(fixture.fid)].reforms, "已实行变法")
            equal(live.reformEffects, saved.factions[tostring(fixture.fid)].reformEffects, "副作用")
            expect(live.gold == saved.factions[tostring(fixture.fid)].gold
                and live.prestige == saved.factions[tostring(fixture.fid)].prestige, "已实行恢复又扣费")
            expect(Policy.getGoldModifier(live) == goldMultiplier, "变法倍率丢失或叠加")
        end
        local raw, calls = Policy.processMonthly, 0
        Policy.processMonthly = function(g) calls = calls + 1; return raw(g) end
        local ok, err = xpcall(function()
            local old = copy(GS.factions[fixture.fid].reformEffects)
            local t = Time.getState()
            Time.restore({ year = t.year, month = t.month, day = 30, hour = 23, speedIndex = 1, paused = false })
            local _, _, speed = Time.getSpeed(); Time.update(1.01 / speed); Time.pause()
            expect(calls == 1, "副作用月结重复")
            for i, effect in ipairs(old) do
                expect(GS.factions[fixture.fid].reformEffects[i].monthsLeft == effect.monthsLeft - 1, "副作用剩余月数错误")
            end
        end, debug.traceback)
        Policy.processMonthly = raw; Time.pause(); assert(ok, err)
    end)
    case("P03 缺已知字段旧档和明确空列表不沿前局", function()
        reset(); local Policy = require("systems.PolicySystem")
        expect(Policy.unlockReform(GS, fixture.fid, assert(Policy.REFORMS[1]).id))
        local old = copy(fixture.seed); old.factions[tostring(fixture.fid)].reformsKnown = nil
        load(old); expect(next(GS.factions[fixture.fid].reformsKnown or {}) == nil, "旧档沿前局已知变法")
        expect(Policy.unlockReform(GS, fixture.fid, assert(Policy.REFORMS[1]).id))
        old.factions[tostring(fixture.fid)].reformsKnown = {}; load(old)
        expect(next(GS.factions[fixture.fid].reformsKnown or {}) == nil, "空列表沿前局解锁")
        old.factions[tostring(fixture.fid)].reformsKnown = nil
        old.factions[tostring(fixture.fid)].reforms = { assert(Policy.REFORMS[1]).id }
        load(old)
        expect(Policy.getReformState(GS.factions[fixture.fid], assert(Policy.REFORMS[1]).id) == "done",
            "旧档已实行状态不能因缺已知字段消失")
    end)
end
local function dynamicCases()
    case("D01 真实建国后JSON恢复实体与领土外交，不重放建国", function()
        reset()
        local Core = require("systems.CoreSystem")
        local parent = assert(GS.getFaction(fixture.fid))
        local lands = {}
        for _, pid in ipairs(parent.provinces) do
            local p = GS.provinces[pid]
            if pid ~= parent.capitalId and not p.isOcean and not p.isWasteland then lands[#lands + 1] = pid end
        end
        expect(#lands >= 2, "缺非首都建国省")
        local pid = assert(tonumber(lands[1]), "缺建国省ID")
        local id = assert(Core.foundNewState(GS, pid, parent.id), "真实建国失败")
        local f = assert(GS.getFaction(id))
        require("systems.CharacterSystem").listOf(GS, id) -- 建真实空容器，不造人才。
        f.gold, f.food = 13, 17 -- 低于复国赠款，检测恢复是否误重放建国。
        GS.provinces[pid].garrison = 31
        require("systems.MilitaryLedger").reconcile(GS, f) -- 真实账对齐；不把建国缓存300当额外兵。
        local saved = copy(Save.collect(GS, Time.getState()))
        fixture.dynamic, fixture.dynamicId = copy(saved), id
        local rawFound, rawOccupy = Core.foundNewState, require("systems.MilitarySystem").occupy
        local calls = 0
        Core.foundNewState = function(...) calls = calls + 1; return rawFound(...) end
        require("systems.MilitarySystem").occupy = function(...) calls = calls + 1; return rawOccupy(...) end
        local ok, err = xpcall(function()
            for _ = 1, 2 do
                load(saved)
                local live = assert(GS.getFaction(id), "存档新国家实体丢失")
                local expected = saved.factions[tostring(id)]
                expect(live.id == id and live.name == expected.name and live.fullName == expected.fullName, "新国身份重抽")
                equal(live.color, expected.color, "新国颜色")
                expect(live.gold == 13 and live.food == 17 and calls == 0, "读档重放建国/赠款/占领")
                expect(live.capitalId == pid and GS.provinces[pid].ownerId == id, "新国领土主人错误")
                expect(GS.provinces[pid].garrison == 31 and live.armySize == 31, "新国真实兵力丢失或复制")
                equal(live.provinces, { pid }, "新国省列表")
                equal(GS.factionProvinces[id], { pid }, "新国反查")
                expect(GS.relations[id][parent.id].atWar == true and GS.relations[parent.id][id].atWar == true, "建国外交丢失")
                local collected = copy(Save.collect(GS, Time.getState())).factions[tostring(id)]
                for field, value in pairs(expected) do equal(collected[field], value, "新国再保存." .. field) end
                -- 老的缺省字段可由恢复器补结构；只比真实已保存事实，不把nil morale当历史事实。
            end
        end, debug.traceback)
        Core.foundNewState = rawFound; require("systems.MilitarySystem").occupy = rawOccupy; assert(ok, err)
        local nextId = assert(Core.foundNewState(GS, lands[2], parent.id))
        expect(nextId > id and GS.getFaction(id) ~= nil, "读档后建国ID冲撞")
    end)
    case("D02 明确空/单人物名单不补人才，旧档缺字段仍迁移", function()
        local saved = copy(assert(fixture.dynamic))
        local id = fixture.dynamicId
        local rec = saved.factions[tostring(id)]
        equal(rec.characters, {}, "新档明确空名单")
        for _ = 1, 2 do load(saved); equal(assert(GS.getFaction(id)).characters, {}, "空名单恢复") end
        local people = saved.factions[tostring(fixture.fid)].characters
        local person = assert(table.remove(people, 2), "缺真实单人物fixture")
        person.factionId, person.isRuler, person.posts = id, false, {}
        rec.characters = { person }
        for _ = 1, 2 do
            load(saved)
            local live = assert(GS.getFaction(id))
            expect(#live.characters == 1 and live.characters[1].id == person.id, "单人名单被补新人")
        end
        rec.characters = nil; load(saved)
        local count = #assert(GS.getFaction(id)).characters
        expect(count >= 4 and count <= 6, "旧档缺名单迁移被意外关闭")
        rec.characters, rec.leaderId = {}, nil
        rec.leader = { name = "旧君兼容", age = 40, admin = 3, diplo = 3, military = 3 }
        load(saved)
        local live = assert(GS.getFaction(id))
        expect(#live.characters == 1 and live.characters[1].isRuler and live.leaderId == live.characters[1].id,
            "旧君主转人物兼容被阻止")
    end)
end
local function coreCases()
    local Core = require("systems.CoreSystem")
    local function year(y)
        Time.restore({ year = y, month = 2, day = 1, hour = 0, speedIndex = 1, paused = true })
    end
    local function historyFixture()
        reset()
        Core.ensureInit(GS)
        local f = assert(GS.getFaction(fixture.fid))
        local pid = assert(tonumber(f.provinces[1]))
        local other
        for fid in pairs(GS.factions) do if fid ~= f.id then other = fid; break end end
        local oid = assert(tonumber(other))
        return f, GS.provinces[pid], oid
    end
    case("H01 国家年史/核心数字键/持有观察游标JSON双恢复", function()
        local f, p, other = historyFixture()
        year(-600)
        f.foundedYear, f.destroyedYear = -720, nil
        local dead = assert(GS.getFaction(other))
        dead.alive, dead.foundedYear, dead.destroyedYear = false, -730, -680
        p.cores = { [f.id] = { gainedYear = -700 }, [other] = { gainedYear = -710, lostYear = -690 } }
        p._coreLastOwner, p._ownerSinceYear = f.id, -650
        local before = copy(p.cores)
        local saved = copy(Save.collect(GS, Time.getState()))
        for _ = 1, 2 do
            load(saved)
            local live = GS.provinces[p.id]
            equal(copy(live.cores), before, "核心历史")
            expect(live.cores[f.id] and live.cores[other] and live.cores[tostring(f.id)] == nil, "核心键未转数字")
            expect(live._coreLastOwner == f.id and live._ownerSinceYear == -650, "观察游标被重置")
            expect(assert(GS.getFaction(f.id)).foundedYear == -720, "建国年丢失")
            local restored = assert(GS.getFaction(other))
            expect(restored.foundedYear == -730 and restored.destroyedYear == -680, "灭亡国史丢失")
        end
    end)
    case("H02 持有两年不赠核心，自然跨年满三年且只结一次", function()
        local f, p = historyFixture()
        year(-600); f.foundedYear = -620
        p.cores, p._coreLastOwner, p._ownerSinceYear = {}, f.id, -602
        local saved = copy(Save.collect(GS, Time.getState()))
        load(saved); load(saved)
        expect(GS.provinces[p.id].cores[f.id] == nil, "读档立刻赠核心")
        local raw, calls = Core.processMonthly, 0
        Core.processMonthly = function(g) calls = calls + 1; return raw(g) end
        local ok, err = xpcall(function()
            Time.restore({ year = -600, month = 12, day = 30, hour = 23, speedIndex = 1, paused = false })
            local _, _, speed = Time.getSpeed(); Time.update(1.01 / speed); Time.pause()
            expect(calls == 1, "自然跨年核心重复月结")
            expect(GS.provinces[p.id].cores[f.id].gainedYear == -599, "满三年未得核心")
        end, debug.traceback)
        Core.processMonthly = raw; Time.pause(); assert(ok, err)
    end)
    case("H03 失地99年保留，100年删除，临时占领不改正式计时", function()
        local f, p, other = historyFixture()
        year(-601); f.foundedYear = -750
        p.cores = { [other] = { gainedYear = -750, lostYear = -700 } }
        p._coreLastOwner, p._ownerSinceYear = f.id, -650
        p.occupiedBy = other
        local saved = copy(Save.collect(GS, Time.getState()))
        load(saved); load(saved)
        local live = GS.provinces[p.id]
        expect(live.cores[other].lostYear == -700, "失地期限丢失")
        Core.processMonthly(GS)
        expect(live.cores[other] ~= nil and live._ownerSinceYear == -650, "99年过早删除或占领改变观察")
        year(-600); Core.processMonthly(GS)
        expect(live.cores[other] == nil, "失地100年仍未删除")
    end)
    case("H04 老档缺历史从保存年观察，不沿前局或立即补核心", function()
        local f, p = historyFixture()
        year(-550)
        local old = copy(Save.collect(GS, Time.getState())); old.coreState = nil
        for _, rec in pairs(old.factions) do rec.foundedYear, rec.destroyedYear = nil, nil end
        for _, rec in pairs(old.provinceStates) do rec.cores, rec._coreLastOwner, rec._ownerSinceYear = nil, nil, nil end
        for _ = 1, 2 do
            load(old)
            local live = GS.provinces[p.id]
            expect(next(live.cores or {}) == nil and live._ownerSinceYear == -550, "旧档赠核心/沿旧计时")
            expect(assert(GS.getFaction(f.id)).foundedYear == -550, "旧档造国家年史")
        end
        year(-548); Core.processMonthly(GS); expect(GS.provinces[p.id].cores[f.id] == nil, "旧档未满三年得核心")
        year(-547); Core.processMonthly(GS); expect(GS.provinces[p.id].cores[f.id] ~= nil, "旧档三年观察无法得核心")
    end)
    case("H05 易主尚未观察不吞更新，新局清ready，保存不初始化", function()
        local f, p, other = historyFixture()
        year(-600)
        p._coreLastOwner, p._ownerSinceYear = other, -650
        local saved = copy(Save.collect(GS, Time.getState()))
        load(saved)
        local live = GS.provinces[p.id]
        expect(live._coreLastOwner == other, "加载吞掉尚未观察的易主")
        Core.processMonthly(GS)
        expect(live._coreLastOwner == f.id and live._ownerSinceYear == -600, "下一观察未重置起点")
        GS.init(fixture.fid)
        expect(not rawget(GS, "_coresReady"), "新局沿前局ready")
        local unready = copy(Save.collect(GS, Time.getState()))
        expect(not rawget(GS, "_coresReady") and unready.coreState.ready == false, "capture偷偷初始化核心")
        load(unready); expect(not rawget(GS, "_coresReady"), "未初始化档恢复误置ready")
        Core.ensureInit(GS); expect(rawget(GS, "_coresReady") == true, "未初始化档无法正常初始化")
    end)
    case("H07 国家存续门槛保留，核心快照不别名或改输入", function()
        local f, p = historyFixture()
        year(-600); f.foundedYear = -601
        p.cores, p._coreLastOwner, p._ownerSinceYear = {}, f.id, -620
        local saved = copy(Save.collect(GS, Time.getState()))
        load(saved); load(saved); Core.processMonthly(GS)
        expect(GS.provinces[p.id].cores[f.id] == nil, "存续不足三年因读档绕过门槛")
        year(-598); Core.processMonthly(GS)
        local live = GS.provinces[p.id]
        expect(live.cores[f.id].gainedYear == -598, "存续满三年仍被阻止")
        local capture = Save.collect(GS, Time.getState())
        capture.provinceStates[tostring(p.id)].cores[tostring(f.id)].gainedYear = -900
        expect(live.cores[f.id].gainedYear == -598, "capture核心条目别名污染运行时")
        local original = copy(saved)
        ContinueGame(saved); Time.pause()
        equal(saved.provinceStates, original.provinceStates, "restore核心输入只读")
    end)
    case("H08 未观察灭亡年份保持nil，不读档/读档跨年一致", function()
        local _, _, other = historyFixture()
        year(-600)
        local f = assert(GS.getFaction(other))
        f.alive, f.foundedYear, f.destroyedYear = false, -700, nil
        local saved = copy(Save.collect(GS, Time.getState()))
        year(-599); Core.processMonthly(GS)
        local expected = f.destroyedYear
        expect(expected == -599, "未加载基准未在下一观察记年")
        load(saved); load(saved)
        expect(assert(GS.getFaction(other)).destroyedYear == nil, "恢复提前编造灭亡年份")
        year(-599); Core.processMonthly(GS)
        expect(assert(GS.getFaction(other)).destroyedYear == expected, "跨年灭亡观察恢复不连续")
    end)
    case("H09 陆地变废土后已保存核心历史仍能恢复", function()
        local f, p = historyFixture()
        p.cores = { [f.id] = { gainedYear = -700 } }
        p._coreLastOwner, p._ownerSinceYear = f.id, -650
        expect(GS.setWasteland(p.id, true), "真实废土接口失败")
        local saved = copy(Save.collect(GS, Time.getState()))
        for _ = 1, 2 do
            load(saved); local live = GS.provinces[p.id]
            expect(live.isWasteland and live.cores[f.id].gainedYear == -700, "废土跳过已保存历史")
            expect(live._coreLastOwner == f.id and live._ownerSinceYear == -650, "废土观察游标丢失")
        end
        expect(GS.setWasteland(p.id, false))
        expect(GS.provinces[p.id].cores[f.id] ~= nil, "恢复陆地后历史消失")
    end)
end
local function cultureCases()
    local Culture = require("systems.CultureSystem")
    local Core = require("systems.CoreSystem")
    local function layout()
        reset()
        local f = assert(GS.getFaction(2))
        expect(#f.provinces == 4, "齐国四省fixture变更")
        for _, pid in ipairs({ 1111, 1062, 1137, 1194 }) do
            local p = GS.provinces[pid]
            expect(p.ownerId == 2 and not p.isOcean and not p.isWasteland, "文化省归属前提失败")
        end
        f.capitalId, f.culture, f.stability = 1111, "荆蛮", 50
        GS.provinces[1111].culture, GS.provinces[1062].culture = "荆蛮", "百越"
        GS.provinces[1137].culture, GS.provinces[1194].culture = "华夏", "华夏"
        return f
    end
    case("C01 省/国文化与摘要惩罚JSON双恢复", function()
        local f = layout()
        local expected = { ownerCulture = "荆蛮", total = 4, foreign = 3, share = 0.625,
            penalty = -3, byCulture = { ["荆蛮"] = 1, ["百越"] = 1, ["华夏"] = 2 } }
        equal(Culture.summary(GS, f), expected, "保存前文化摘要")
        local saved = copy(Save.collect(GS, Time.getState()))
        fixture.culture = copy(saved)
        for _ = 1, 2 do
            load(saved)
            local live = assert(GS.getFaction(2))
            expect(live.culture == "荆蛮", "国家文化快照丢失")
            equal(Culture.summary(GS, live), expected, "恢复文化摘要")
            local count, value = 0, 0
            for _, rule in ipairs(Modifiers.rules_) do
                if rule.source == "culture:unrest" then
                    count = count + 1
                    expect(type(rule.value) == "function", "文化规则不是动态函数")
                    if type(rule.value) == "function" then value = rule.value(GS, { faction = live }) end
                end
            end
            expect(count == 1 and value == -3, "文化规则丢失或重复")
            local collected = copy(Save.collect(GS, Time.getState()))
            expect(collected.factions["2"].culture == "荆蛮" and collected.provinceStates["1062"].culture == "百越", "文化再保存丢失")
        end
        local Economy = require("systems.EconomySystem")
        local Policy = require("systems.PolicySystem")
        local rawEconomy, rawCulture = Economy.processMonth, Culture.processMonthly
        local econCalls, cultureCalls = 0, 0
        Economy.processMonth = function(g, index)
            econCalls = econCalls + 1
            local live = assert(GS.getFaction(2))
            local stability = live.stability
            local delta = Modifiers.applyFloat(Policy.getStabilityDelta(live), "faction", "stabilityDelta", { gameState = GS, faction = live })
            local result = rawEconomy(g, index)
            expect(live.stability == math.max(-100, math.min(100, stability + delta)), "真实经济文化管道效果未一致落账")
            return result
        end
        Culture.processMonthly = function(g) cultureCalls = cultureCalls + 1; return rawCulture(g) end
        local ok, err = xpcall(function()
            local t = Time.getState()
            Time.restore({ year = t.year, month = 2, day = 30, hour = 23, speedIndex = 1, paused = false })
            local _, _, speed = Time.getSpeed(); Time.update(1.01 / speed); Time.pause()
            expect(econCalls == 1 and cultureCalls == 1, "文化自然月重复结算")
        end, debug.traceback)
        Economy.processMonth, Culture.processMonthly = rawEconomy, rawCulture; Time.pause(); assert(ok, err)
    end)
    case("C02 迁都改变实时摘要，不改国家快照与核心文化得分", function()
        local f = layout(); f.capitalId = 1137
        local expected = { ownerCulture = "华夏", total = 4, foreign = 2, share = 0.5,
            penalty = -2, byCulture = { ["荆蛮"] = 1, ["百越"] = 1, ["华夏"] = 2 } }
        local y = math.floor(Time.getTime())
        local entry = { lostYear = y }
        local southern = Core.scoreFor(GS, 2, entry, GS.provinces[1062], y)
        local central = Core.scoreFor(GS, 2, entry, GS.provinces[1137], y)
        expect(southern == central * 1.5 and central > 0, "保存前核心文化加分错误")
        local saved = copy(Save.collect(GS, Time.getState()))
        for _ = 1, 2 do
            load(saved); local live = assert(GS.getFaction(2))
            expect(live.capitalId == 1137 and live.culture == "荆蛮", "迁都覆盖国家文化快照")
            equal(Culture.summary(GS, live), expected, "迁都实时摘要")
            expect(Core.scoreFor(GS, 2, entry, GS.provinces[1062], y) == southern
                and Core.scoreFor(GS, 2, entry, GS.provinces[1137], y) == central, "文化/国史恢复后核心分改变")
        end
    end)
    case("C03 旧档缺文化不沿前局，省事实与国家缺值分开", function()
        load(assert(fixture.culture))
        local old = copy(fixture.culture)
        for _, rec in pairs(old.factions) do rec.culture = nil end
        for _, rec in pairs(old.provinceStates) do rec.culture = nil end
        load(old)
        local f = assert(GS.getFaction(2))
        expect(f.culture ~= "荆蛮" and Culture.summary(GS, f).penalty == 0, "旧档沿前局文化")
        for _, pid in ipairs(f.provinces) do expect(GS.provinces[pid].culture == "华夏", "旧档省默认失败") end
        local partial = copy(fixture.culture); partial.factions["2"].culture = nil
        load(partial)
        expect(Culture.summary(GS, assert(GS.getFaction(2))).penalty == -3, "国家缺字段误清省文化")
    end)
end
local function eventBoundaryCases()
    case("E08 灭亡国待办跳过，别国待办不堵当前国抽取", function()
        reset(); EventSystem.dismissAll()
        local others = {}
        for fid in pairs(GS.factions) do if fid ~= fixture.fid then others[#others + 1] = fid end end
        local other = assert(tonumber(others[1]))
        local f = assert(GS.getFaction(other))
        expect(EventSystem.forcePending("harvest_good", other, f))
        f.alive = false
        local dead = copy(Save.collect(GS, Time.getState())); load(dead)
        expect(#EventSystem.getPendingList() == 0, "已灭亡国待办仍恢复")
        reset(); EventSystem.dismissAll()
        expect(EventSystem.forcePending("harvest_good", other, assert(GS.getFaction(other))))
        local saved = copy(Save.collect(GS, Time.getState())); load(saved); load(saved)
        expect(#EventSystem.getPendingList() == 1, "别国活待办被误删")
        local rawPick, rawRandom, calls = EventSystem.pick, math.random, 0
        EventSystem.pick = function(g, nation)
            calls = calls + 1; expect(nation.id == fixture.fid, "抽给错误国家")
            return assert(Events.get("harvest_good"))
        end
        math.random = function() return 0 end
        local ok, err = xpcall(function()
            EventSystem.processMonthly(GS)
            expect(calls == 1 and #EventSystem.getPendingList() == 2, "别国待办永久阻断当前国")
            EventSystem.processMonthly(GS)
            expect(calls == 1, "本国已有待办仍堆新事件")
        end, debug.traceback)
        EventSystem.pick, math.random = rawPick, rawRandom; assert(ok, err)
    end)
end
local function coldCase()
    case("H06 新进程未开新局直接ContinueGame接叛乱且不重复", function()
        local Core = require("systems.CoreSystem")
        local Hooks = require("systems.Hooks")
        expect(not rawget(Core, "_hooked") and not Hooks.summary().rebellion, "冷读档前已启动新局/注册Core")
        GS.init(2)
        Time.restore({ year = -600, month = 2, day = 1, hour = 0, speedIndex = 1, paused = true })
        local saved = copy(Save.collect(GS, Time.getState()))
        load(saved); load(saved)
        expect(Hooks.summary().rebellion == 1, "冷读档缺钩子或重复注册")
        local f = assert(GS.getFaction(2))
        local pid = assert(tonumber(f.provinces[1]))
        GS.provinces[pid].cores = {}
        local raw, calls = Core.handleRebellion, 0
        Core.handleRebellion = function(...) calls = calls + 1; return raw(...) end
        local ok, err = xpcall(function()
            expect(Hooks.fire("rebellion", { gameState = GS, provinceId = pid }) == 1, "真实叛乱钩子报错")
            expect(calls == 1 and GS.provinces[pid].ownerId ~= 2, "冷读档叛乱未真实转让或多调用")
        end, debug.traceback)
        Core.handleRebellion = raw; assert(ok, err)
    end)
end
local function run()
    if os.getenv("SAVE_COLD_TEST") == "1" then
        coldCase()
        case("99 十槽与最近迁移标记只读不变", function() equal(slots(), slotsBefore, "玩家槽") end)
        print(string.format("[SaveState] RESULT passed=%d failed=%d", passed, failed))
        print(failed == 0 and "[SaveState] ALL PASS" or "[SaveState] FAILED")
        return
    end
    case("00 真实开局与隔离fixture", function()
        expect(os.getenv("SHOT_MODE") == "1", "须SHOT_MODE=1进入真实开局")
        Time.pause()
        fixture.fid = assert(GS.playerFactionId, "未绑定真实国君")
        fixture.seed = copy(Save.collect(GS, Time.getState()))
    end)
    if fixture.seed then eventCases(); policyCases(); dynamicCases(); coreCases(); cultureCases(); eventBoundaryCases() end
    case("99 十槽与最近迁移标记只读不变", function() equal(slots(), slotsBefore, "玩家槽") end)
    print(string.format("[SaveState] RESULT passed=%d failed=%d", passed, failed))
    print("[SaveState] NOT TESTED 本专项以外字段、真实文件槽写入、文化registry配置、手机、像素、多年长局")
    print(failed == 0 and "[SaveState] ALL PASS" or "[SaveState] FAILED")
end
function Start()
    slotsBefore = slots(); gameStart()
    SubscribeToEvent("Update", "HandleSaveStateValidation")
end
---@param eventType string
---@param eventData UpdateEventData
function HandleSaveStateValidation(eventType, eventData)
    if done then return end
    frames = frames + 1; if frames < 18 then return end
    done = true
    local ok, err = xpcall(run, debug.traceback)
    if not ok then print("[SaveState] FAIL HARNESS " .. tostring(err)) end
    engine:Exit()
end
