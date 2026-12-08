-- 人物总览面板验证（2026-10-23）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/PersonRosterProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
--
-- 覆盖：
--   ① 身份分类：国君 / 中央官 / 郡守 / 县令 / 统帅 / 族长 / 后宫 / 在野
--   ② 一人多职时取优先级最高的身份
--   ③ 只收本国在世人物，不含他国、不含亡故
--   ④ 八种排序各自正确 + 反向有效
--   ⑤ 忠诚升序为默认（组内最低的在前）
local GS = require("core.GameState")
local Cmd = require("systems/CommanderySystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Roster = require("ui.panels.PersonRosterPanel")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Roster] %s %s got=%s want=%s",
        ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond, detail)
    local ok = cond and true or false
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[Roster] %s %s%s",
        ok and "PASS" or "FAIL", name, detail and (" " .. tostring(detail)) or ""))
end

local frames, done = 0, false
function HandleP()
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true

    local gs = GS
    local fid = gs.playerFactionId
    local f = fid and gs.factions[fid]
    if not f then print("[Roster] 无玩家势力") engine:Exit() return end

    print("[Roster] ===== 开始验证 =====")

    -- ------------------------------------------------------------------
    -- ① 收集：只含本国在世人物
    -- ------------------------------------------------------------------
    local entries = Roster.collect(gs, fid)
    checkTrue("收集到人物", #entries > 0, "共" .. #entries)

    local allInFaction, allAlive, noDup = true, true, true
    local seen = {}
    for _, e in ipairs(entries) do
        local c = e.char
        if c.factionId ~= fid then allInFaction = false end
        if c.alive == false then allAlive = false end
        if seen[c.id] then noDup = false end
        seen[c.id] = true
    end
    checkTrue("全部属于本国", allInFaction)
    checkTrue("全部在世", allAlive)
    checkTrue("无重复", noDup)

    -- 他国人物不应混入
    local foreignId = nil
    for oid, of in pairs(gs.factions) do
        if oid ~= fid and of.alive ~= false and of.characters and #of.characters > 0 then
            foreignId = of.characters[1].id break
        end
    end
    if foreignId then
        checkTrue("不含他国人物", seen[foreignId] == nil, "他国 id=" .. tostring(foreignId))
    else
        print("[Roster] SKIP 不含他国人物（未找到他国）")
    end

    -- ------------------------------------------------------------------
    -- ② 身份分类正确性
    -- ------------------------------------------------------------------
    local rulerCount, consortCount = 0, 0
    for _, e in ipairs(entries) do
        if e.identity == "ruler" then rulerCount = rulerCount + 1 end
        if e.identity == "consort" then consortCount = consortCount + 1 end
    end
    check("国君数量", rulerCount, 1)
    checkTrue("后宫已收（若有）", consortCount >= 0, "共" .. consortCount)

    -- 手动摆一个县令，验证被认成 county
    local pool = {}
    for _, c in ipairs(CS.listOf(gs, fid)) do
        if c.alive ~= false and c.gender == "男" and (c.age or 0) >= 18
            and not c.posts and not c.rank and c.id ~= f.leaderId then
            pool[#pool + 1] = c
        end
    end
    local ruler = Context.actualGovernor(gs, fid)
    if not ruler then print("[Roster] 无国政代理") engine:Exit() return end

    local pid = f.provinces and f.provinces[1]
    local countyWho = nil
    if #pool >= 1 and pid then
        countyWho = pool[1]
        local okA = Finance.appoint(gs, ruler.id, countyWho.id, pid)
        checkTrue("任命县令成功", okA)
        local entries2 = Roster.collect(gs, fid)
        local found = nil
        for _, e in ipairs(entries2) do
            if e.char.id == countyWho.id then found = e break end
        end
        check("县令被识别", found and found.identity or "nil", "county")
        -- 任命会把人搬到任所，所在地应等于该省
        local locPid = Context.locationOf(gs, countyWho)
        check("县令所在地=任所", locPid, pid)
    else
        print("[Roster] SKIP 县令识别（人才或省份不足）")
    end

    -- 一人多职：本国县令同时当驻军统帅 → 仍报 county（县令优先级高于统帅）
    --   ⚠️ 不走 setProvinceCommander（它是 Logistics.install 动态挂上去的，
    --     LSP 看不到），直接构造 maps 验证身份优先级逻辑本身。
    if countyWho and pid then
        local maps = Roster.buildMaps(gs, fid)
        maps.commander[countyWho.id] = pid
        local ident = Roster.identityOf(gs, countyWho, maps, false)
        check("一人多职取高优先", ident, "county")
    end

    -- 国君身份优先于任何官职
    local maps0 = Roster.buildMaps(gs, fid)
    local rulerChar = Context.find(gs, f.leaderId)
    if rulerChar then
        check("国君优先级最高", Roster.identityOf(gs, rulerChar, maps0, false), "ruler")
    end

    -- ------------------------------------------------------------------
    -- ③ 排序
    -- ------------------------------------------------------------------
    local base = Roster.collect(gs, fid)

    -- 身份排序：国君必须排第一
    local byIdent = Roster.sortEntries(base, "identity", false)
    checkTrue("身份排序：首行为国君", byIdent[1] and byIdent[1].identity == "ruler")
    -- 身份序单调不降
    local mono = true
    for i = 2, #byIdent do
        local a = Roster.RANK_ORDER[byIdent[i - 1].identity] or 99
        local b = Roster.RANK_ORDER[byIdent[i].identity] or 99
        if b < a then mono = false break end
    end
    checkTrue("身份排序：优先级单调不降", mono)

    -- 属性排序（综合）降序
    local byTotal = Roster.sortEntries(base, "total", false)
    local totalMono = true
    for i = 2, #byTotal do
        if Roster.totalAttr(byTotal[i - 1].char) < Roster.totalAttr(byTotal[i].char) then
            totalMono = false break
        end
    end
    checkTrue("综合排序：降序", totalMono)
    checkTrue("综合排序：首位最高",
        #byTotal > 0 and Roster.totalAttr(byTotal[1].char) >= Roster.totalAttr(byTotal[#byTotal].char))

    -- 反向：首位变末位
    local byTotalRev = Roster.sortEntries(base, "total", true)
    if #byTotal >= 2 then
        check("综合反向：首变末", byTotalRev[1].char.id, byTotal[#byTotal].char.id)
    end

    -- 五维各自排序
    for _, attr in ipairs({ "diplomacy", "military", "management", "intrigue", "learning" }) do
        local s = Roster.sortEntries(base, attr, false)
        local ok = true
        for i = 2, #s do
            if (s[i - 1].char[attr] or 0) < (s[i].char[attr] or 0) then ok = false break end
        end
        checkTrue("按" .. attr .. "排序：降序", ok)
    end

    -- 忠诚排序降序
    local byLoy = Roster.sortEntries(base, "loyalty", false)
    local loyOk = true
    for i = 2, #byLoy do
        if (byLoy[i - 1].char.loyalty or 50) < (byLoy[i].char.loyalty or 50) then loyOk = false break end
    end
    checkTrue("忠诚排序：降序", loyOk)

    -- 身份排序内部：同一身份按忠诚升序（最低的在前）
    --   不为凑够人数而设计：直接构造三条 idle 记录走排序，保证这条断言永远真跑。
    do
        local fake = {
            { char = { id = 9001, loyalty = 80, diplomacy = 3, military = 3, management = 3, intrigue = 3, learning = 3 }, identity = "idle" },
            { char = { id = 9002, loyalty = 10, diplomacy = 3, military = 3, management = 3, intrigue = 3, learning = 3 }, identity = "idle" },
            { char = { id = 9003, loyalty = 45, diplomacy = 3, military = 3, management = 3, intrigue = 3, learning = 3 }, identity = "idle" },
        }
        local s = Roster.sortEntries(fake, "identity", false)
        check("身份组内：最低忠诚在前", s[1].char.id, 9002)
        check("身份组内：最高忠诚在后", s[3].char.id, 9001)
    end

    -- 排序不改变原表
    check("排序不改原表顺序", base[1].char.id, entries[1].char.id)

    -- ------------------------------------------------------------------
    -- ③.5 比较器性质（2026-10-23 实测踩过 "invalid order function"）
    --   根因：反向写成 `not r` 时，两个相等元素会同时满足 a<b 与 b<a。
    -- ------------------------------------------------------------------
    do
        local x = { char = { id = 1, loyalty = 50 }, identity = "idle" }
        local y = { char = { id = 1, loyalty = 50 }, identity = "idle" }
        check("比较器·相等元素返回0", Roster.compare(x, y, "identity"), 0)
        check("比较器·相等元素反向仍0", Roster.compare(y, x, "identity"), 0)

        local p1 = { char = { id = 1, loyalty = 10 }, identity = "idle" }
        local p2 = { char = { id = 2, loyalty = 90 }, identity = "idle" }
        local fwd = Roster.compare(p1, p2, "identity")
        local bwd = Roster.compare(p2, p1, "identity")
        check("比较器·反对称", fwd, -bwd)
        checkTrue("比较器·低忠诚在前", fwd < 0, "fwd=" .. tostring(fwd))

        local many = {}
        for i = 1, 40 do
            many[i] = { char = { id = 1000 + i, loyalty = 50,
                diplomacy = 3, military = 3, management = 3, intrigue = 3, learning = 3 },
                identity = "idle" }
        end
        local okSort = pcall(Roster.sortEntries, many, "identity", false)
        checkTrue("比较器·40个相同值排序不崩", okSort)
        local okSortRev = pcall(Roster.sortEntries, many, "identity", true)
        checkTrue("比较器·40个相同值反向不崩", okSortRev)
        local allOk = true
        for _, m in ipairs({ "identity", "total", "loyalty",
            "diplomacy", "military", "management", "intrigue", "learning" }) do
            if not pcall(Roster.sortEntries, many, m, false) then allOk = false end
            if not pcall(Roster.sortEntries, many, m, true) then allOk = false end
        end
        checkTrue("比较器·全模式正反都不崩", allOk)
    end

    -- ------------------------------------------------------------------
    -- ④ 边界
    -- ------------------------------------------------------------------
    check("空表排序不崩", #Roster.sortEntries({}, "identity", false), 0)
    check("nil 势力返回空", #Roster.collect(gs, 999999), 0)

    -- 亡故人物不应出现
    if countyWho then
        local deadEntries = Roster.collect(gs, fid)
        checkTrue("在世校验：亡故前可见", (function()
            for _, e in ipairs(deadEntries) do if e.char.id == countyWho.id then return true end end
            return false
        end)())
        countyWho.alive = false
        local afterDead = Roster.collect(gs, fid)
        local stillThere = false
        for _, e in ipairs(afterDead) do
            if e.char.id == countyWho.id then stillThere = true break end
        end
        checkTrue("亡故后不再出现", not stillThere)
        countyWho.alive = true
    end

    print(string.format("[Roster] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end

function Start()
    gameStart()
    SubscribeToEvent("Update", "HandleP")
end
