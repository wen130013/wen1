-- 第三批接续规则：真实谱系/正式亡档/私人金粮/国家继位与摄政，不写玩家槽。
-- only ALL PASS表示通过；JSON record/index/活表副本不是第二份资产。
local Succ = require("systems.PersonSuccession")
local Family = require("systems.FamilySystem")
local Context = require("core.PlayerContext")
local CS = require("systems.CharacterSystem")
local Leader = require("systems.LeaderSystem")
local Prof = require("systems.ProfessionSystem")
local Actions = require("systems.FamilyActions")
local Finance = require("systems.LocalFinance")
local Buildings = require("systems.BuildingSystem")
local Time = require("core.TimeSystem")
local Bootstrap = require("systems.GameBootstrap")
local Hooks = require("systems.Hooks")

local assertions, passed, failed = 0, 0, 0
local function expect(ok, why) assertions = assertions + 1; assert(ok, why) end
local function near(a, b, why)
    expect(type(a) == "number" and math.abs(a - b) < 1e-6,
        (why or "数值不闭合") .. "; actual=" .. tostring(a) .. " expected=" .. tostring(b))
end
local function key(id) return string.format("%.0f", id) end
local function stamp(m) return { year = -770 + math.floor((m - 1) / 12), month = (m - 1) % 12 + 1 } end
local function copy(t) return cjson.decode(cjson.encode(t)) end
local function equal(a, b, path)
    path = path or "state"
    if type(b) ~= "table" then
        if type(b) == "number" then near(a, b, path) else expect(a == b, path .. "字段不符") end
        return
    end
    expect(type(a) == "table", path .. "非表")
    for k, v in pairs(b) do equal(a[k], v, path .. "." .. tostring(k)) end
    for k in pairs(a) do expect(b[k] ~= nil, path .. "多字段" .. tostring(k)) end
end
local function fixture()
    Time.init(); Time.pause()
    local gs = { playerContextVersion = 1, playerCharacterId = 1, playerFactionId = 1, viewFactionId = 1,
        phase = "playing", mortalityEnabled = false, factions = {}, provinces = {},
        armies = {}, battles = {}, wars = {}, relations = {}, manpower = {} }
    for fid = 1, 2 do
        local pid, cid = fid == 1 and 1 or 99, fid == 1 and 1 or 90
        gs.factions[fid] = { id = fid, name = "国" .. fid, alive = true, leaderId = cid,
            leader = { name = "君" .. fid, age = 50, admin = 3, diplo = 3, military = 3 },
            capitalId = pid, provinces = { pid }, characters = {}, consorts = {}, gold = 1000, food = 1000,
            policies = {}, techs = {}, armySize = 0, morale = 100, prestige = 0, stability = 60,
            mainUnitId = "light_inf", provinceCommanders = {} }
        gs.provinces[pid] = { id = pid, name = "省" .. pid, ownerId = fid, neighbors = {}, terrain = "平原",
            culture = "华夏", baseGold = 10, baseFood = 20, population = 0, garrison = 0, morale = 90 }
    end
    gs.addMessage = function() end
    local people = {}
    local function add(id, age, gender, fid)
        local c = { id = id, name = "人物" .. id, age = age, gender = gender or "男", factionId = fid or 1,
            alive = true, ancestryKnown = true, management = 3, diplomacy = 3, military = 3,
            intrigue = 3, learning = 3, traits = {}, birthMonth = Family.month(stamp(1)) - age * 12,
            householdId = "home:" .. id, houseId = "house:" .. id,
            personal = { gold = 0, goods = { grain = 0 }, provinceId = (fid or 1) == 1 and 1 or 99 } }
        people[id] = c
        local list = gs.factions[c.factionId].characters
        list[#list + 1] = c
        return c
    end
    add(1, 50).isRuler = true; add(90, 50, "男", 2).isRuler = true
    for _, row in ipairs({ {2,30}, {3,25}, {4,20,"女"}, {5,12}, {6,10}, {7,8,"女"},
        {8,18}, {9,18}, {10,35,"女"}, {11,40}, {12,22}, {13,16}, {14,17}, {15,15}, {16,32,"女"} }) do
        add(table.unpack(row))
    end
    Family.ensure(gs, stamp(1)); Finance.ensure(gs); Buildings.ensure(gs); Prof.ensure(gs); Succ.ensure(gs); CS.rebuildIndex(gs)
    gs.playerCharacterRecord = people[1]
    return gs, people, add
end
local function refresh(gs) Family.ensure(gs, Time.getState()); CS.rebuildIndex(gs) end
local function die(gs, c, m)
    Family.archive(gs, c, stamp(m or 1))
    for _, f in pairs(gs.factions) do
        for _, list in ipairs({ f.characters, f.consorts }) do
            for i = #list, 1, -1 do if list[i].id == c.id then table.remove(list, i) end end
        end
    end
    refresh(gs)
    return c
end
local function estate(gs, c) return assert(gs.successionState.estates[key(c.id) .. ":" .. key(c.deathMonth)], "缺死亡遗产receipt") end
local function ids(list)
    local out = {}; for _, c in ipairs(list) do out[#out + 1] = c.id end; return out
end
local function canonical(gs)
    local out = {}
    for _, f in pairs(gs.factions) do
        for _, list in ipairs({ f.characters, f.consorts }) do for _, c in ipairs(list) do out[c.id] = c end end
    end
    for _, c in pairs(gs.familyState.deceased) do out[c.id] = c end
    return out
end
local function total(gs, held)
    local gold, grain = held or 0, 0
    for _, f in pairs(gs.factions) do gold = gold + f.gold; grain = grain + f.food end
    for _, c in pairs(canonical(gs)) do gold = gold + c.personal.gold; grain = grain + (c.personal.goods and c.personal.goods.grain or 0) end
    for _, a in pairs(gs.localFinanceState.accounts) do expect(a.kind == "local", "proxy国库二计"); gold = gold + a.gold end
    for _, h in pairs(gs.familyState.households) do gold = gold + h.gold end
    for _, h in pairs(gs.familyState.houses) do gold = gold + h.gold end
    for _, p in pairs(gs.familyState.programs) do gold = gold + p.balance end
    for _, t in pairs(gs.familyState.tasks) do gold = gold + (t.remaining or 0) end
    for _, course in pairs(gs.familyState.professions.courses) do
        for _, student in pairs(course.students) do gold = gold + (student.remaining or 0) end
    end
    for _, r in pairs(gs.successionState.estates) do gold = gold + r.remainingGold; grain = grain + (r.remainingGoods.grain or 0) end
    for _, sink in pairs(gs.familyState.consumption) do gold = gold + sink.amount end
    for _, sink in pairs(gs.familyState.professions.consumption) do grain = grain + (sink.grain or 0) end
    for _, sink in pairs(gs.buildingState.accounts) do gold = gold + sink.construction + sink.repairs + sink.upkeep end
    -- transferredGold/Goods、refund.amount、playerCharacterRecord、_charIndex只收据/别名，绝不相加。
    return gold, grain
end
local function conservation(gs, gold, grain, held) local a,b=total(gs, held); near(a,gold,"总金守恒"); near(b,grain,"总粮守恒") end
local function process(gs, m) return Succ.process(gs, stamp(m or 1)) end
local function restore(gs)
    -- fixture回调不属于Save纯数据；只排除该已声明运行时字段，真实持久根仍完整JSON。
    local data = {}; for k,v in pairs(gs) do if k ~= "addMessage" then data[k] = v end end
    local saved = copy(data)
    local factions, provinces = {}, {}
    for id,f in pairs(saved.factions) do factions[assert(tonumber(id))] = f end
    for id,p in pairs(saved.provinces) do provinces[assert(tonumber(id))] = p end
    saved.factions, saved.provinces = factions, provinces
    -- 仅实体map数字键恢复；estate/deceased/course/account稳定string key不改。
    refresh(saved); Finance.ensure(saved); Buildings.ensure(saved); Prof.ensure(saved); Succ.reconcile(saved)
    return saved
end
local function noChange(gs, fn)
    local before = copy({ family = gs.familyState, succession = gs.successionState, factions = gs.factions, actor = gs.playerCharacterId })
    fn()
    equal(copy({ family = gs.familyState, succession = gs.successionState, factions = gs.factions, actor = gs.playerCharacterId }), before)
end
local function withRandom(value, fn)
    local raw = math.random
    math.random = function(a,b) if a == nil then return value end; return b and math.floor((a+b)/2) or 1 end
    local ok,err=xpcall(fn,debug.traceback); math.random=raw; assert(ok,err)
end

local function genealogy()
    local gs,p = fixture()
    p[2].parentId, p[3].parentId, p[4].motherId = 1,1,1
    p[5].parentId,p[6].parentId = 2,3
    p[1].childIds = {4,3,2,2}
    p[10].name = p[1].name; p[10].houseId = p[1].houseId -- 同姓/宗族不造后代
    refresh(gs)
    equal(ids(Succ.candidates(gs,1)),{2,5,3,6,4},"分支优先父母事实")
    die(gs,p[2]); equal(ids(Succ.candidates(gs,1)),{5,3,6,4},"长子死孙代位")
    expect(Family.find(gs,2) == gs.familyState.deceased["2"],"未取真实亡档")
end
local function childEdgesAndCycles()
    local gs,p=fixture()
    p[1].childIds={3,2,2,11}; p[11].parentId=10 -- 冲突childIds不得造血缘
    p[2].childIds={5}; p[5].childIds={1}; p[3].motherId=1; p[5].parentId=2
    p[2].parentId,p[2].motherId=1,1
    refresh(gs)
    equal(ids(Succ.candidates(gs,1)),{2,5,3},"单向旧childIds/双亲重复/环visited")
    expect(#Succ.candidates(gs,999)==0,"坏ID凭姓名补血缘")
end
local function stableBirth()
    local gs,p=fixture()
    p[8].parentId,p[9].parentId=1,1
    p[8].birthMonth,p[9].birthMonth=100,100
    p[4].motherId,p[4].birthMonth=1,1 -- 女性年长仍按已定男性优先
    refresh(gs); equal(ids(Succ.candidates(gs,1)),{8,9,4},"同龄ID稳定")
    p[9].birthMonth=99; equal(ids(Succ.candidates(gs,1)),{9,8,4},"精确出生月优先于age")
end
local function preferred()
    local gs,p=fixture(); p[2].parentId,p[3].parentId=1,1; refresh(gs)
    expect(Succ.prefer(gs,1,3),"当前本人合法后代拒预选")
    expect(gs.playerCharacterId==1 and gs.factions[1].leaderId==1 and p[3].personal.gold==0,"预选立刻bind/发王位/资产")
    expect(not Succ.prefer(gs,2,5) and not Succ.prefer(gs,1,10),"非本人/非后代可预选")
    expect(Succ.prefer(gs,1,nil) and p[1].personal.preferredSuccessorId==nil,"清预选失效")
    expect(Succ.prefer(gs,1,3)); die(gs,p[3]); p[1].personal.gold=9; die(gs,p[1]); process(gs)
    expect(gs.playerCharacterId==2 and estate(gs,p[1]).heirId==2,"预选死者不回默认合法后代")
    near(p[2].personal.gold,9)
end
local function crossNationYoung()
    local gs,p,add=fixture(); local child=add(91,7,"女",2); child.motherId=1; refresh(gs)
    p[1].personal.gold,p[1].personal.goods.grain=8.25,3
    local g,f=total(gs); die(gs,p[1]); process(gs)
    expect(gs.playerCharacterId==91 and gs.playerFactionId==nil and gs.viewFactionId==2,"跨国幼年个人后代未接续/误国政")
    near(child.personal.gold,8.25); near(child.personal.goods.grain,3)
    expect(gs.factions[1].leaderId~=91 and gs.factions[2].leaderId==90,"个人接续偷外国王位")
    expect(not Context.canAct(gs,"政策",2),"幼年后代获全国权"); conservation(gs,g,f)
end
local function publicPrivate()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs)
    expect(Finance.appoint(gs,1,12,1)); expect(Finance.transfer(gs,1,1,180))
    local localAccount=assert(Finance.resolve(gs,"local:1:1"))
    -- 私人接续主体改为真地方官12，其亲子2不会因本例国君死亡同时正常继位。
    p[2].parentId=12; refresh(gs); expect(Context.bind(gs,12))
    gs.familyState.households[p[12].householdId].gold=21
    gs.familyState.houses[p[12].houseId].gold=22
    p[12].personal.gold,p[12].personal.goods.grain=17.25,4
    local g,f=total(gs); local national,localGold=gs.factions[1].gold,localAccount.gold
    die(gs,p[12]); process(gs)
    near(p[12].personal.gold,0); near(p[12].personal.goods.grain,0)
    near(p[2].personal.gold,17.25); near(p[2].personal.goods.grain,4)
    near(gs.factions[1].gold,national); near(localAccount.gold,localGold)
    near(gs.familyState.households[p[12].householdId].gold,21); near(gs.familyState.houses[p[12].houseId].gold,22)
    expect(not Finance.authorize(gs,2,1,"local:1:1"),"继承地方官公权")
    expect(not p[2].posts and not p[2].isRuler and gs.factions[1].leaderId==1,"私人接续世袭公职/王位")
    local r=estate(gs,p[12]); near(r.remainingGold,0); near(r.transferredGold,17.25); near(r.transferredGoods.grain,4)
    conservation(gs,g,f); noChange(gs,function() process(gs); process(gs,2) end)
end
local function unallocated()
    local gs,p=fixture(); p[1].personal.gold,p[1].personal.goods.grain=7.5,3.25
    local g,f=total(gs); die(gs,p[1]); process(gs)
    expect(gs.playerCharacterId==nil and gs.playerFactionId==nil and gs.phase=="playing","无后代未旁观/删世界")
    local r=estate(gs,p[1]); expect(r.status=="unallocated" and r.heirId==nil and r.heirChosen,"无后代未锁未分配")
    near(p[1].personal.gold,0); near(p[1].personal.goods.grain,0)
    near(r.remainingGold,7.5); near(r.remainingGoods.grain,3.25); conservation(gs,g,f)
    noChange(gs,function() process(gs); process(gs,2) end)
end
local function zeroReceipt()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs); die(gs,p[1])
    local stats=process(gs); local r=estate(gs,p[1])
    expect(stats.deaths==1 and stats.bound==1 and r.status=="allocated","0余额未建立一次receipt")
    near(r.transferredGold,0); near(r.remainingGold,0)
    expect(gs.successionState.playerReceipts[key(p[1].id)..":"..key(p[1].deathMonth)].heirId==2,"0余额人物未接")
    noChange(gs,function() process(gs) end)
end
local function invalidEvidence()
    local gs,p=fixture(); p[1].personal.gold=44; p[2].parentId=1; refresh(gs)
    p[1].alive=false -- 无archive，不能仅死flag制造遗产/后代接续
    for i=#gs.factions[1].characters,1,-1 do if gs.factions[1].characters[i].id==1 then table.remove(gs.factions[1].characters,i) end end
    gs.playerCharacterRecord=copy(p[1]); refresh(gs)
    process(gs)
    expect(gs.playerCharacterId==nil and gs.playerFactionId==nil,"坏死记录未旁观")
    expect(next(gs.successionState.estates)==nil and next(gs.familyState.deceased)==nil,"坏记录伪造archive/estate")
    near(p[2].personal.gold,0,"未知资产发继承人"); near(p[1].personal.gold,44,"无事实来源被擅自清资产")
    gs.playerCharacterId=999; gs.playerCharacterRecord={id=999,factionId=1,alive=true,personal={gold=55}}
    process(gs); expect(gs.playerCharacterId==nil and not Context.canAct(gs,"征召",1),"坏ID自动绑王位")
    expect(next(gs.successionState.estates)==nil,"失效ID编遗产")
end
local function duplicateCopies()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs)
    p[1].personal.gold,p[1].personal.goods.grain=11.5,2
    die(gs,p[1]); local dead=copy(p[1]); gs.factions[1].characters[#gs.factions[1].characters+1]=dead
    gs.playerCharacterRecord=copy(p[1]); gs._charIndex={[1]=copy(p[1])}
    local copies={dead,gs.playerCharacterRecord,gs._charIndex[1]}
    local g,f=total(gs); process(gs)
    near(p[2].personal.gold,11.5,"三个JSON副本复制私钱"); near(p[2].personal.goods.grain,2)
    for _,c in ipairs(copies) do near(c.personal.gold,0); near(c.personal.goods.grain,0) end
    conservation(gs,g,f)
    local saved=restore(gs); local a,b=total(saved); conservation(saved,a,b); noChange(saved,function() process(saved) end)
end
local function lateRefunds()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs)
    p[1].personal.gold=20
    local held=7; p[1].personal.gold=p[1].personal.gold-held -- 明确外部未付退款托管来源，不从receipt.amount造钱
    local g,f=total(gs,held); die(gs,p[1]); process(gs)
    near(p[2].personal.gold,13)
    expect(Context.bind(gs,10),"改扮fixture失败")
    local payer={kind="personal",payerId=1}
    local ok,paid=Prof.refund(gs,payer,5,"late:1",stamp(2)); expect(ok); near(paid,5); held=held-paid
    near(p[1].personal.gold,5,"真实迟退没回dead钱包")
    process(gs,2); near(p[2].personal.gold,18); near(p[1].personal.gold,0)
    expect(gs.playerCharacterId==10 and estate(gs,p[1]).refundKeys["late:1"],"迟返二次bind/未记来源")
    local again,amount=Prof.refund(gs,payer,5,"late:1",stamp(2)); expect(again); near(amount,0)
    noChange(gs,function() process(gs,2) end); conservation(gs,g,f,held)
    local success,value=Prof.refund(gs,payer,2,"late:2",stamp(3)); expect(success); near(value,2); held=held-value
    process(gs,3); near(p[2].personal.gold,20); near(held,0); conservation(gs,g,f,held)
end
local function lockedForwardChain()
    local gs,p=fixture()
    p[2].parentId=1; p[3].parentId,p[4].parentId=2,2; p[5].motherId=4
    refresh(gs); p[1].personal.gold=20; local held=7; p[1].personal.gold=13
    local g,f=total(gs,held); die(gs,p[1]); process(gs)
    expect(Succ.prefer(gs,2,4)); die(gs,p[2],2); process(gs,2)
    expect(gs.playerCharacterId==4 and estate(gs,p[2]).heirId==4,"B未用preferred次分支D")
    near(p[4].personal.gold,13); near(p[3].personal.gold,0)
    local ok,paid=Prof.refund(gs,{kind="personal",payerId=1},5,"A:late5",stamp(3)); expect(ok); held=held-paid
    process(gs,3); near(p[4].personal.gold,18); near(p[3].personal.gold,0,"Alate改选长C")
    expect(estate(gs,p[1]).heirId==2 and estate(gs,p[1]).recipientId==4,"迟退款修改原继承收据")
    expect(Succ.prefer(gs,4,5)); die(gs,p[4],4); process(gs,4)
    expect(gs.playerCharacterId==5); near(p[5].personal.gold,18)
    expect(Context.bind(gs,10))
    local success,value=Prof.refund(gs,{kind="personal",payerId=1},2,"A:late2",stamp(5)); expect(success); held=held-value
    process(gs,5); near(p[5].personal.gold,20); near(p[3].personal.gold,0)
    expect(gs.playerCharacterId==10 and estate(gs,p[1]).recipientId==5,"两代forward二次bind/default换枝")
    conservation(gs,g,f,held); noChange(gs,function() process(gs,5) end)
end
local function deathAndLateSamePass()
    local gs,p=fixture(); p[2].parentId=1; p[3].parentId,p[4].parentId=2,2; refresh(gs)
    p[1].personal.gold=15; local held=5; p[1].personal.gold=10
    local g,f=total(gs,held); die(gs,p[1]); process(gs)
    expect(Succ.prefer(gs,2,4)); die(gs,p[2],2)
    local ok,paid=Prof.refund(gs,{kind="personal",payerId=1},5,"samePass:late5",stamp(2)); expect(ok); held=held-paid
    process(gs,2) -- B首次建立estate且A晚款必须同一次走B既定D，不能等下一月补偿。
    near(p[4].personal.gold,15); near(p[3].personal.gold,0)
    near(p[1].personal.gold,0); near(p[2].personal.gold,0)
    near(estate(gs,p[1]).remainingGold,0); expect(estate(gs,p[1]).status=="allocated" and estate(gs,p[1]).recipientId==4,"同次死亡forward暂留A晚款")
    expect(gs.playerCharacterId==4 and estate(gs,p[2]).heirId==4,"同次forward忽略D预选")
    conservation(gs,g,f,held); noChange(gs,function() process(gs,2) end)
end
local function failedForward()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs)
    p[1].personal.gold=10; local held=3; p[1].personal.gold=7
    local g,f=total(gs,held); die(gs,p[1]); process(gs); die(gs,p[2],2); process(gs,2)
    expect(gs.playerCharacterId==nil,"B无后代仍有扮演")
    local ok,paid=Prof.refund(gs,{kind="personal",payerId=1},3,"blocked:late",stamp(3)); expect(ok); held=held-paid
    process(gs,3); local r=estate(gs,p[1]); near(r.remainingGold,3)
    expect(r.status=="unallocated" and r.heirId==2,"无合法forward重挑其他人")
    near(estate(gs,p[2]).remainingGold,7); near(p[1].personal.gold,0); near(p[2].personal.gold,0)
    conservation(gs,g,f,held); noChange(gs,function() process(gs,3) end)
end
local function receiptNotMoney()
    local gs,p=fixture(); p[2].parentId=1; refresh(gs); p[1].personal.gold=5; die(gs,p[1]); process(gs)
    -- 只有paid来源收据、实际wallet为0，不可按r.amount再发，公共/失败收据不记为私人迟返。
    gs.familyState.professions.refunds["receipt:only"]={payerKind="personal",payerId=1,status="paid",amount=999}
    gs.familyState.professions.refunds["receipt:failed"]={payerKind="personal",payerId=1,status="pending",amount=999}
    gs.familyState.professions.refunds["receipt:public"]={payerKind="public",payerId=1,status="paid",amount=999}
    process(gs,2); near(p[2].personal.gold,5)
    local r=estate(gs,p[1]); expect(r.refundKeys["receipt:only"] and not r.refundKeys["receipt:failed"] and not r.refundKeys["receipt:public"],"迟来源分类不严")
    noChange(gs,function() process(gs,2) end)
end
local function realCourseCancel()
    local gs,p=fixture(); p[16].learning=10; p[1].personal.gold=20
    p[2].parentId,p[5].parentId=1,2; refresh(gs)
    expect(Prof.choose(gs,16,"scholar")); expect(Prof.start(gs,16,"teach",{offerOnly=true},stamp(1)))
    expect(Prof.start(gs,1,"student",{teacherId=16,studentId=1,payerId=1},stamp(1)))
    local g,f=total(gs); near(p[1].personal.gold,14)
    die(gs,p[1]); process(gs)
    near(p[2].personal.gold,20,"真实课escrow未先退原死payer再继承")
    near(p[1].personal.gold,0); expect(not p[16].personal.taskId,"死学生取消未收先生任务")
    conservation(gs,g,f); noChange(gs,function() process(gs) end)
end
local function sameYearDeaths()
    local gs,p=fixture(); p[2].parentId,p[5].parentId=1,2; refresh(gs)
    p[1].personal.gold,p[2].personal.gold=7,4
    local g,f=total(gs)
    gs._successionYearInProgress=true; die(gs,p[1]); die(gs,p[2])
    expect(process(gs).deferred and gs.playerCharacterId==1,"年度一半抢bind已将死亡子")
    gs._successionYearInProgress=nil; process(gs)
    expect(gs.playerCharacterId==5,"同年父子死孙接续")
    near(p[5].personal.gold,11); near(p[1].personal.gold,0); near(p[2].personal.gold,0); conservation(gs,g,f)
    noChange(gs,function() process(gs) end)
end
local function nationalSeparation()
    local gs,p,add=fixture(); local foreign=add(91,30,"男",2); foreign.parentId=1
    p[2].parentId=1; p[5].parentId=2; refresh(gs); die(gs,p[2])
    local list=CS.inheritanceOrder(gs,1)
    expect(list[1] and list[1].id==5,"国家无孙代位/挑外国")
    for _,c in ipairs(list) do expect(c.factionId==1 and Family.live(gs,c.id)==c,"国家候选非本国真人") end
    expect(not CS.applySuccession(gs,1,foreign),"传foreign heir直接夺本国王位")
    expect(Succ.prefer(gs,1,91)); die(gs,p[1]); expect(CS.applySuccession(gs,1,p[5])==p[5]); process(gs)
    expect(gs.factions[1].leaderId==5 and gs.playerCharacterId==91,"国家继位与人物preference串线")
    expect(gs.playerFactionId==nil,"跨国个人接续得本国控制")
end
local function regencyAuthority()
    local gs,p=fixture(); p[5].parentId=1; refresh(gs)
    p[11].management,p[11].diplomacy,p[11].military,p[11].intrigue,p[11].learning=10,10,10,10,10
    expect(CS.applySuccession(gs,1,p[5])==p[5]); CS.processRegency(gs)
    expect(gs.factions[1].regentId==11,"摄政不是有效同国高能力成人")
    expect(Context.bind(gs,5)); expect(gs.playerFactionId==nil and not Context.canAct(gs,"政策",1),"幼主国政越权")
    expect(Context.bind(gs,11)); expect(gs.playerFactionId==1 and Context.canAct(gs,"政策",1),"真摄政没有国政控制")
    expect(Context.actualGovernor(gs,1)==p[11] and Context.isGovernor(gs,p[11]),"actualGovernor不是真实摄政")
    gs.factions[1].regentId=90; expect(Context.actualGovernor(gs,1)==nil,"外国摄政夺权")
    gs.factions[1].regentId=15; expect(Context.actualGovernor(gs,1)==nil,"15岁摄政夺权")
    gs.factions[1].regentId=11; p[11].training_=1; expect(Context.actualGovernor(gs,1)==nil,"历练摄政有权"); p[11].training_=nil
    p[11].alive=false; expect(Context.actualGovernor(gs,1)==nil,"死亡摄政有权"); p[11].alive=true
    p[5].age=nil; expect(Context.actualGovernor(gs,1)==nil,"未知年龄君主获成年权")
    -- 同一权限用例覆盖非有限年龄：读取不能授权，维护不能保留/选中无效摄政。
    local regentAge=p[11].age
    for _, invalid in ipairs({ {label="NaN",age=0/0}, {label="+inf",age=math.huge}, {label="-inf",age=-math.huge} }) do
        p[5].age=invalid.age; p[11].age=regentAge; gs.factions[1].regentId=11
        expect(Context.actualGovernor(gs,1)==nil,"非有限君主年龄"..invalid.label.."授权国政")
        expect(Context.controlledFactionId(gs)==nil and not Context.canAct(gs,"政策",1),"非有限君主年龄"..invalid.label.."经摄政获得操作权")
        CS.processRegency(gs)
        expect(gs.factions[1].regentId==nil,"非有限君主年龄"..invalid.label.."仍保留摄政")
        p[5].age=12; p[11].age=invalid.age; gs.factions[1].regentId=11
        expect(Context.actualGovernor(gs,1)==nil and not Context.isGovernor(gs,p[11]),"非有限摄政年龄"..invalid.label.."获国政权")
        expect(Context.controlledFactionId(gs)==nil and not Context.canAct(gs,"政策",1),"非有限摄政年龄"..invalid.label.."获政策操作权")
        CS.processRegency(gs)
        expect(gs.factions[1].regentId~=11,"非有限摄政年龄"..invalid.label.."维护仍保留")
        gs.factions[1].regentId=nil; CS.processRegency(gs)
        expect(gs.factions[1].regentId~=11,"非有限摄政年龄"..invalid.label.."被重新选中")
    end
    p[11].age=regentAge; p[5].age=12; gs.factions[1].regentId=11
    expect(Context.actualGovernor(gs,1)==p[11] and Context.canAct(gs,"政策",1),"恢复有限年龄后合法摄政误拦")
end
local function politicalVsHousehold()
    local gs,p=fixture(); expect(CS.applySuccession(gs,1,p[15])==p[15]); CS.processRegency(gs)
    local regent=gs.factions[1].regentId; expect(regent~=nil)
    p[15].age=16; CS.processRegency(gs); expect(gs.factions[1].regentId==nil,"16不亲政")
    expect(Context.bind(gs,15)); expect(gs.playerFactionId==1,"16政治成年未控制")
    expect(Actions.authorizeWork(gs,15,15,stamp(1)),"16真君主公共供货被18全局门槛误挡")
    expect(not Actions.startWork(gs,14,stamp(1)),"17家庭劳务提前成年")
    p[14].learning=8
    expect(not Prof.choose(gs,14,"scholar"),"17先生职业提前成年")
    near(Family.cost(gs,Family.household(gs,p[14])),0.25,"17生活不是儿童价")
    p[14].age=18; near(Family.cost(gs,Family.household(gs,p[14])),0.5,"18生活不是成人价")
    expect(Actions.startWork(gs,14,stamp(1)),"18实际普通劳务仍误拦")
end
local function regentSupply()
    local gs,p=fixture(); expect(CS.applySuccession(gs,1,p[5])==p[5]); CS.processRegency(gs)
    local governor=assert(Context.actualGovernor(gs,1)); expect(Context.bind(gs,governor.id))
    local national=gs.factions[1].gold; expect(Actions.authorizeWork(gs,governor.id,15,stamp(1)))
    near(gs.factions[1].gold,national-15,"摄政劳务不是实扣国库")
    near(gs.familyState.programs["1:1"].balance,15)
    expect(not Actions.authorizeWork(gs,5,15,stamp(1)),"幼主供货越权")
    p[12].posts={minister=true}; refresh(gs)
    expect(Prof.authorizeDuty(gs,governor.id,12,1),"摄政Prof供货与国家控制不一致")
    expect(not Prof.authorizeDuty(gs,5,12,1),"幼主Prof职责越权")
    expect(Finance.appoint(gs,governor.id,12,1),"摄政地方任命与national权限不一致")
end
local function deadNationAge()
    local gs,p=fixture(); gs.factions[1].alive=false; gs.factions[1].provinces={}; gs.provinces[1].ownerId=2
    p[2].parentId=1; p[1].personal.gold=7; p[2].personal.gold=8; refresh(gs)
    withRandom(1,function() CS.processYear(gs,stamp(13)); Leader.processYear(gs,stamp(13)); CS.processRegency(gs); process(gs,13) end)
    expect(p[1].age==51 and p[2].age==31,"亡国活人未增龄/旧王龄双增")
    expect(p[1].alive~=false and p[2].alive~=false and next(gs.familyState.deceased)==nil,"亡国自动杀人")
    expect(next(gs.successionState.estates)==nil,"活亡国人物分遗产")
    near(p[1].personal.gold,7); near(p[2].personal.gold,8); expect(gs.playerCharacterId==1 and gs.playerFactionId==nil,"亡国活主角自动继承/有权")
    gs.mortalityEnabled=true
    withRandom(0,function() CS.processYear(gs,stamp(25)); Leader.processYear(gs,stamp(25)); process(gs,25) end)
    expect(gs.familyState.deceased["1"] and gs.familyState.deceased["2"],"亡国全体含旧君主无自然死亡")
    expect(gs.factions[1].alive==false,"死亡复活亡国")
end
local function bootstrapYear()
    local gs,p=fixture(); p[2].parentId=1; p[5].parentId=2; refresh(gs)
    local yearCalls, monthCalls, dayCalls, hooks=0,0,0,0
    local rawMonth=_G.OnNewMonth
    _G.OnNewMonth=function() monthCalls=monthCalls+1 end
    Bootstrap.setDeps({GameState=gs,TimeSystem=Time,LeaderSystem=Leader,OnNewDay=function() dayCalls=dayCalls+1 end})
    local hook=Hooks.on("year",function(payload) if payload.gameState==gs then hooks=hooks+1 end end)
    local ok,err=xpcall(function()
        Bootstrap.buildSteps(1)[2].fn() -- 真实bootstrap只执行时间注册步骤；不自写year次序。
        Time.on("year",function() yearCalls=yearCalls+1 end)
        Time.restore({year=-770,month=12,day=30,hour=23,speedIndex=1,paused=false})
        local _,_,speed=Time.getSpeed()
        withRandom(1,function() Time.update(1.01/speed) end); Time.pause()
        expect(yearCalls==1 and monthCalls==1 and dayCalls==1 and hooks==1,"自然跨年不是一次真实year/month/day/hook")
        expect(p[1].age==51 and p[2].age==31,"真实bootstrap年链双增/漏增")
        expect(gs.successionState and gs.phase=="playing","年链未保持续world")
    end,debug.traceback)
    Hooks.off(hook); _G.OnNewMonth=rawMonth; assert(ok,err)
end
local function bootstrapDeaths()
    local gs,p=fixture(); p[2].parentId=1; p[5].parentId=2; refresh(gs)
    p[1].personal.gold,p[2].personal.gold=7,4
    p[2].alive=false -- 年度要先归档已确认死亡子，再国君判死，不能选将死子当新王。
    gs.factions[2].alive=false
    local g,f=total(gs); local rawMonth=_G.OnNewMonth; local monthCalls=0
    _G.OnNewMonth=function() monthCalls=monthCalls+1 end
    Bootstrap.setDeps({GameState=gs,TimeSystem=Time,LeaderSystem=Leader,OnNewDay=function() end})
    local hookCalls,hookActor=0,0
    local hook=Hooks.on("year",function(payload)
        if payload.gameState==gs then hookCalls=hookCalls+1; hookActor=gs.playerCharacterId or 0 end
    end)
    local ok,err=xpcall(function()
        Bootstrap.buildSteps(1)[2].fn()
        Time.restore({year=-770,month=12,day=30,hour=23,speedIndex=1,paused=false})
        local _,_,speed=Time.getSpeed(); withRandom(0,function() Time.update(1.01/speed) end); Time.pause()
        expect(monthCalls==1 and hookCalls==1 and hookActor==5,"真实year hook先于完整人物接续")
        expect(gs.playerCharacterId==5 and gs.factions[1].leaderId==5,"年链选将死子/漏孙代位")
        near(p[5].personal.gold,11,"实际年链父子资产不闭合")
        expect(gs.familyState.deceased["1"] and gs.familyState.deceased["2"],"实际年链未正式归档父子")
        near(p[1].personal.gold,0); near(p[2].personal.gold,0); conservation(gs,g,f)
        expect(gs.phase=="playing" and not gs._successionYearInProgress,"年度事务未结束/中止world")
    end,debug.traceback)
    Hooks.off(hook); _G.OnNewMonth=rawMonth; assert(ok,err)
end
local function jsonIdempotence()
    local gs,p=fixture(); p[2].parentId=12; refresh(gs); expect(Context.bind(gs,12)); p[12].personal.gold,p[12].personal.goods.grain=9.25,3.5
    local g,f=total(gs); die(gs,p[12]); process(gs)
    for _=1,3 do gs=restore(gs); conservation(gs,g,f); noChange(gs,function() process(gs) end) end
    expect(gs.playerCharacterId==2 and gs.factions[1].leaderId==1,"JSON私人接续重挑新君")
    near(assert(Family.live(gs,2)).personal.gold,9.25)
end
local function freshRequireCycles()
    local modules={"core.PlayerContext","systems.FamilySystem","systems.CharacterSystem","systems.PersonSuccession"}
    local previous={}; for _,name in ipairs(modules) do previous[name]=package.loaded[name] end
    local ok,err=xpcall(function()
        for _,first in ipairs(modules) do
            for _,name in ipairs(modules) do package.loaded[name]=nil end
            require(first)
            local ctx=require("core.PlayerContext"); local family=require("systems.FamilySystem")
            local character=require("systems.CharacterSystem"); local succession=require("systems.PersonSuccession")
            expect(type(ctx.bind)=="function" and type(ctx.actualGovernor)=="function" and type(ctx.sync)=="function",first.."加载Context半成品")
            expect(type(family.ensure)=="function" and type(family.archive)=="function" and type(family.live)=="function",first.."加载Family半成品")
            expect(type(character.inheritanceOrder)=="function" and type(character.processYear)=="function",first.."加载Character半成品")
            expect(type(succession.process)=="function" and type(succession.candidates)=="function" and type(succession.prefer)=="function",first.."加载Succ半成品")
            local ruler={id=1,name="fresh普通人",factionId=1,age=40,gender="男",alive=true,personal={gold=3,goods={grain=1}}}
            local child={id=2,name="fresh子",factionId=1,age=20,gender="男",alive=true,parentId=1,personal={gold=0}}
            local king={id=3,name="fresh真王",factionId=1,age=45,gender="男",alive=true,isRuler=true,personal={gold=0}}
            local gs={factions={[1]={id=1,alive=true,leaderId=3,
                leader={name=king.name,age=45,admin=3,diplo=3,military=3},characters={ruler,child,king},consorts={}}},
                provinces={},playerCharacterId=1,playerContextVersion=1}
            family.ensure(gs,stamp(1)); succession.ensure(gs)
            expect(ctx.actualGovernor(gs,1)==king and succession.candidates(gs,1)[1]==child,first.."fresh真实候选/权限错误")
            family.archive(gs,ruler,stamp(1)); table.remove(gs.factions[1].characters,1); family.ensure(gs,stamp(1))
            succession.process(gs,stamp(1))
            expect(gs.playerCharacterId==2 and ctx.controlledFactionId(gs)==nil,first.."fresh接续/权限串线")
            near(child.personal.gold,3,first.."fresh遗产实转"); near(ruler.personal.gold,0,first.."fresh源未清")
        end
    end,debug.traceback)
    for _,name in ipairs(modules) do package.loaded[name]=previous[name] end
    assert(ok,err)
end
local function run()
    local cases={
        {"真实父母后代/孙代位/分支稳定",genealogy}, {"旧childIds/冲突亲子/环visited",childEdgesAndCycles},
        {"男性优先/精确出生月/同龄ID",stableBirth}, {"本人预选清除与失效默认",preferred},
        {"跨国幼年个人接续不赠王位",crossNationYoung}, {"公私遗产清源/地方及共有不继承",publicPrivate},
        {"无后代旁观/未分配estate保金粮",unallocated}, {"零余额死亡/接续receipt幂等",zeroReceipt},
        {"仅record/坏ID不造死档遗产",invalidEvidence}, {"三副本canonical资产/清源JSON",duplicateCopies},
        {"真实迟退款原deadwallet/收据一次不二bind",lateRefunds}, {"迟退款沿两代既定preferred链",lockedForwardChain},
        {"迟退款同次B死亡/既定D单遍forward",deathAndLateSamePass},
        {"forward无合法后代原estate保留",failedForward}, {"paid收据非钱/失败公共不混私人",receiptNotMoney},
        {"真课取消先退款再遗产",realCourseCancel}, {"同年父子死亡先完成全死亡再孙接",sameYearDeaths},
        {"国家本国孙继位与个人preference分离",nationalSeparation}, {"幼主摄政真实权限/死亡迁国训练年龄",regencyAuthority},
        {"政治16/家庭18资格分开",politicalVsHousehold}, {"真摄政国家/Prof/Family/local供货一致",regentSupply},
        {"亡国活人增龄不分遗产/自然死亡",deadNationAge}, {"真实Bootstrap自然年/月/hook链",bootstrapYear},
        {"实际Bootstrap父子同年死/孙代位/hook末尾",bootstrapDeaths},
        {"三次JSON恢复遗产不重复/王位不串",jsonIdempotence},
        {"四种fresh require起头关键export/真接续无半成品",freshRequireCycles},
    }
    for _,entry in ipairs(cases) do
        local ok,err=xpcall(entry[2],debug.traceback)
        if ok then passed=passed+1; print("[PersonSuccessionValidation] PASS "..entry[1])
        else failed=failed+1; print("[PersonSuccessionValidation] FAIL "..entry[1]..": "..tostring(err)) end
    end
    print(string.format("[PersonSuccessionValidation] RESULT passed=%d failed=%d assertions=%d",passed,failed,assertions))
    expect(failed==0,"专项存在失败，exit0不是通过")
    print("[PersonSuccessionValidation] ALL PASS；未测手机/自然长局/像素视觉，不写玩家槽")
end
function Start()
    local ok,err=xpcall(run,debug.traceback)
    if not ok then print("[PersonSuccessionValidation] FAIL SUMMARY "..tostring(err)) end
    engine:Exit()
end
