-- 定额高压 → 逼搜刮 验证（2026-10-20 考课制补做）。
-- 运行：SHOT_MODE=1 ./.cli/UrhoXRuntime tests/QuotaPressureProbe.lua -tapcode_dir=/workspace -tool_mode -graphicsheadless -nosound
local GS = require("core.GameState")
local Quota = require("systems/QuotaSystem")
local Tax = require("systems/TaxDisposal")
local Order = require("systems/ProvinceOrderSystem")
local Finance = require("systems.LocalFinance")
local CS = require("systems/CharacterSystem")
local Context = require("core.PlayerContext")
local Time = require("core.TimeSystem")
require("main")
local gameStart = Start

local pass, fail = 0, 0
local function check(name, got, want)
    local ok = (got == want)
    if ok then pass = pass + 1 else fail = fail + 1 end
    print(string.format("[QP] %s %s got=%s want=%s", ok and "PASS" or "FAIL", name, tostring(got), tostring(want)))
end
local function checkTrue(name, cond)
    check(name, cond and true or false, true)
end

local frames, done = 0, false
function HandleP(e, d)
    if done then return end
    frames = frames + 1
    if frames < 5 then return end
    done = true
    local gs = GS
    ---@diagnostic disable-next-line: undefined-field
    local f = gs.factions[gs.playerFactionId]
    if not f then print("[QP] 无玩家势力") engine:Exit() return end
    ---@diagnostic disable-next-line: undefined-field
    ---@type number
    local pid = f.provinces[1]
    local p = gs.provinces[pid]
    local ruler = Context.actualGovernor(gs, f.id)
    if not ruler then print("[QP] 无国政代理") engine:Exit() return end

    local pool = {}
    for _, c in ipairs(CS.listOf(gs, f.id)) do
        if c.alive and c.gender == "男" and (c.age or 0) >= 18 and not c.posts then pool[#pool + 1] = c end
    end
    if #pool < 1 then print("[QP] 人才不足") engine:Exit() return end
    assert(Finance.appoint(gs, ruler.id, pool[1].id, pid), "任命失败")
    local gov = pool[1]
    gov.personal = gov.personal or {}
    gov.traits = { "贪婪" }

    local season = Time.getSeason and Time.getSeason() or "春"
    local baseGold = require("systems.EconomySystem").getProvinceIncome(p, season, nil)

    -- 1) 定额 ≤ 基础税 → **不**搜刮
    p.quotaTarget = baseGold * 0.8
    p.quotaPaid = 0
    p.mood = 60
    local goldBefore = gov.personal.gold or 0
    Tax.settle(gs)
    check("定额不高·不加征", p.extortedThisMonth or 0, 0)
    check("定额不高·民心不动", Order.getMood(gs, pid), 60)

    -- 2) 定额 > 基础税 → 逼搜刮（加征入私库、民心跌、记入实缴）
    p.quotaTarget = baseGold * 1.5
    p.quotaPaid = 0
    p.mood = 60
    gov.personal.gold = 0
    Tax.settle(gs)
    local ext = p.extortedThisMonth or 0
    checkTrue("定额高压·有加征", ext > 0)
    -- 私库增量 = 加征额 + 私吞额（私吞是另一条路，也进私库）→ 只验证加征那部分入账
    local sip = Tax.siphonOf(gs, pid)
    check("定额高压·钱入私库", gov.personal.gold, ext + sip)
    checkTrue("定额高压·民心跌", Order.getMood(gs, pid) < 60)
    checkTrue("加征记入实缴", (p.quotaPaid or 0) >= ext)

    -- 3) 加征有上限（不能无限刷）
    p.quotaTarget = baseGold * 100      -- 定额高得离谱
    p.quotaPaid = 0
    gov.personal.gold = 0
    p.mood = 60
    Tax.settle(gs)
    local ext2 = p.extortedThisMonth or 0
    -- 上限含性格系数（贪婪 1.6）：baseGold × 0.5 × 1.6
    checkTrue("加征有上限", ext2 <= baseGold * 0.5 * 1.6 + 0.01)

    -- 3.5) 性格影响加征额（2026-10-20 补）：贪婪搜得比公正狠
    local function extortOf(traits)
        gov.traits = traits
        p.quotaTarget = baseGold * 100
        p.quotaPaid = 0
        gov.personal.gold = 0
        p.mood = 60
        Tax.settle(gs)
        return p.extortedThisMonth or 0
    end
    local extGreedy = extortOf({ "贪婪" })
    local extHonest = extortOf({ "公正" })
    checkTrue("贪婪搜得比公正狠", extGreedy > extHonest)
    checkTrue("公正抗得住压力", extHonest < extGreedy * 0.5)
    gov.traits = { "贪婪" }

    -- 4) 手动 extort 也受上限（含性格）
    local okOver = Tax.extort(gs, pid, baseGold * 10)
    checkTrue("手动超限被拒", not okOver)

    -- 5) 搜刮 → 民心跌到阈值 → 考课「酷」
    p.mood = 10
    p.quotaShort = false
    p.corruptionExposed = false
    p.taxSiphonTotal = 0
    local Assess = require("systems/AssessmentSystem")
    local r = Assess.assessOne(gs, pid, Finance.appointment(gs, pid), 1000)
    check("搜刮到民心低 → 酷", r and r.verdict, "cruel")

    print(string.format("[QP] 结果 PASS=%d FAIL=%d", pass, fail))
    engine:Exit()
end
function Start() gameStart(); SubscribeToEvent("Update", "HandleP") end
