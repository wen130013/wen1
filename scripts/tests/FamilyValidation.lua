-- 家族规则专项：资金守恒、合法婚育、家谱与JSON任务连续；不写玩家存档。
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local CS = require("systems.CharacterSystem")
local Time = require("core.TimeSystem")

local function close(a, b) assert(math.abs(a - b) < 0.000001, tostring(a) .. " ~= " .. tostring(b)) end
local function fixture()
    local people = {
        { id = 1, name = "国君", gender = "男", age = 35, factionId = 1, alive = true, isRuler = true, ancestryKnown = true },
        { id = 2, name = "甲", gender = "男", age = 28, factionId = 1, alive = true, ancestryKnown = true },
        { id = 3, name = "乙", gender = "女", age = 26, factionId = 1, alive = true, ancestryKnown = true },
        { id = 4, name = "丙", gender = "男", age = 17, factionId = 1, alive = true, ancestryKnown = true },
    }
    local gs = { factions = { [1] = { id = 1, alive = true, leaderId = 1, gold = 100, capitalId = 7, characters = people } },
        provinces = { [7] = { id = 7, ownerId = 1, name = "都城" } }, playerCharacterId = 1 }
    Family.ensure(gs, {year=-770,month=1})
    CS.rebuildIndex(gs)
    return gs, people
end
local function total(gs)
    local sum = gs.factions[1].gold
    for _, c in ipairs(Family.people(gs, true)) do sum = sum + c.personal.gold end
    for _, h in pairs(gs.familyState.households) do sum = sum + h.gold end
    for _, h in pairs(gs.familyState.houses) do sum = sum + h.gold end
    for _, p in pairs(gs.familyState.programs) do sum = sum + p.balance end
    for _, task in pairs(gs.familyState.tasks) do sum = sum + (task.remaining or 0) end
    for _, entry in pairs(gs.familyState.consumption) do sum = sum + entry.amount end
    return sum
end
local function run()
    Time.init()
    local gs, people = fixture()
    local ruler, a, b, young = table.unpack(people)
    assert(a.personal.gold == 0 and gs.factions[1].gold == 100, "初始化凭空给钱")
    assert(not Actions.authorizeWork(gs, a.id, 15), "普通人动用国庫")
    assert(not Actions.startWork(gs, a.id), "无预算发工资")
    assert(not Actions.startWork(gs, young.id), "未成年务工")
    assert(not Family.canMarry(gs, a, young), "未成年婚配")
    assert(Actions.authorizeWork(gs, ruler.id, 15))
    close(total(gs),100)
    assert(Actions.startWork(gs, a.id))
    assert(not Actions.startWork(gs, a.id), "重复接任务")
    local taskId = a.personal.taskId
    close(total(gs),100)
    Actions.settle(gs, {year=-770,month=2})
    close(a.personal.gold,1) -- 1.5工资 - 独居成人0.5生活
    close(total(gs),100)
    local before = a.personal.gold
    Actions.settle(gs,{year=-770,month=2})
    close(a.personal.gold,before)
    local copied = cjson.decode(cjson.encode(gs))
    -- 数字国家/省键跨JSON转字符串，fixture只按指定实体键重建，不盲转所有表。
    copied.factions = { [1]=copied.factions["1"] or copied.factions[1] }
    copied.provinces = { [7]=copied.provinces["7"] or copied.provinces[7] }
    Family.ensure(copied)
    local restored = Family.live(copied,2)
    assert(restored.personal.taskId == taskId and Family.task(copied,restored).progress == 1, "任务JSON丢失")
    Actions.settle(copied,{year=-770,month=3})
    close(restored.personal.gold,2)
    close(total(copied),100)
    Actions.settle(copied,{year=-770,month=4})
    assert(not restored.personal.taskId and copied.familyState.tasks[taskId].status == "complete")
    close(total(copied),100)
    assert(not Actions.support(gs,a.id,b.id,999), "资助透支")
    assert(not Actions.support(gs,a.id,b.id,0/0), "NaN资助")
    assert(Actions.support(gs,a.id,b.id,0.25))
    close(total(gs),100)
    local op = Family.opinion(gs,b.id,a.id)
    assert(Actions.support(gs,a.id,b.id,0.25))
    assert(Family.opinion(gs,b.id,a.id)==op, "重复点击刷资助好感")
    for month=1,7 do
        assert(Actions.care(gs,a.id,b.id,{year=-770,month=month}))
        assert(not Actions.care(gs,a.id,b.id,{year=-770,month=month}), "同月重复关怀")
    end
    assert(Family.opinion(gs,b.id,a.id)==18, "关怀累计超12或资助未记6")
    assert(Family.opinion(gs,a.id,b.id)==0, "好感错误对称")
    assert(Actions.proposeMarriage(gs,a.id,b.id))
    assert(not a.spouseId and Actions.proposal(gs,b), "提议未经同意变婚姻")
    assert(Actions.respondMarriage(gs,b.id,true))
    assert(a.spouseId==b.id and b.spouseId==a.id and a.householdId==b.householdId)
    assert(Family.canBirth(gs,a,b))
    local child = CS.bearChild(gs,gs.factions[1],a,b)
    assert(child and child.id > 4 and child.parentId==a.id and child.motherId==b.id, "合法出生未登记双亲或ID碰撞")
    assert(child.titleFrom~="公子" and child.loyalty~=100, "普通孩子强套王族")
    assert(child.householdId==a.householdId and child.houseId==a.houseId)
    assert(not Family.canBirth(gs,a,b), "生育间隔失效")
    child.age=20
    assert(not Family.canMarry(gs,a,child), "已婚/直系可婚")
    local unknown={id=99,name="旧档未知",age=30,gender="女",alive=true,factionId=1}
    gs.factions[1].characters[#gs.factions[1].characters+1]=unknown
    Family.ensure(gs)
    assert(not Family.canMarry(gs,people[4],unknown))
    people[4].age=20
    assert(not Family.canMarry(gs,people[4],unknown), "未知祖先当无近亲")
    local childCount=#a.childIds
    Family.archive(gs,child)
    for i,c in ipairs(gs.factions[1].characters) do if c.id==child.id then table.remove(gs.factions[1].characters,i);break end end
    CS.rebuildIndex(gs)
    assert(CS.getById(gs,child.id)==child and not Family.live(gs,child.id))
    CS.childrenOf(gs,a)
    assert(#a.childIds==childCount, "查询删除亡故子女ID")
    assert(#CS.childrenOf(gs,a,true)==1, "全家谱缺亡故子女")
    local s = cjson.decode(cjson.encode(gs.familyState))
    assert(s.deceased[tostring(child.id)].parentId==a.id, "亡故家谱JSON丢失")
    assert(not Actions.care(gs,child.id,a.id), "死者行动")
    -- 任务取消退款同额、未付款不消失。
    local g2, p2=fixture()
    assert(Actions.authorizeWork(g2,1,4.5))
    assert(Actions.startWork(g2,2))
    p2[2].posts={minister=true}
    Actions.settle(g2,{year=-770,month=2})
    assert(not p2[2].personal.taskId)
    close(Actions.workProgram(g2,p2[2]).balance,4.5)
    close(total(g2),100)
    -- 具名监听替换，不清其他模块监听。
    Time.init()
    local named,other=0,0
    Time.on("month",function() other=other+1 end)
    Time.onNamed("month","family.test",function() named=named+10 end)
    Time.onNamed("month","family.test",function() named=named+1 end)
    Time.restore({year=-770,month=1,day=30,hour=23,speedIndex=1,paused=false})
    Time.update(1)
    assert(named==1 and other==1,"具名监听未替换或清了其他监听")
    Time.init() -- 后续fixture合同统一在1月接受，2月结算。
    -- 日常任务AI真实预算与全员覆盖，不替玩家同意或接任务。
    local ai = require("systems.PersonAI")
    local ag, ap = fixture()
    ag.playerCharacterId=2;ag.playerFactionId=nil;ag.factions[1].gold=225
    local stats=ai.processMonth(ag,{year=-770,month=1})
    close(stats.authorizedGold,4.5)
    assert(not ap[2].personal.taskId,"AI替玩家自主接任务")
    assert(stats.visited==2,"未覆盖玩家同国NPC或把未成年算成人")
    assert(ai.processMonth(ag,{year=-770,month=1}).duplicate)
    local noBudget=fixture();noBudget.playerCharacterId=2;noBudget.factions[1].gold=224
    close(ai.processMonth(noBudget,{year=-770,month=1}).authorizedGold,0)
    local playerRuler=fixture();playerRuler.factions[1].gold=225
    close(ai.processMonth(playerRuler,{year=-770,month=1}).authorizedGold,0)
    -- 过期/对象死亡不永久锁死提议；旧档未成年小ID仍回父母家庭。
    local proposalGs, pp=fixture()
    assert(Actions.proposeMarriage(proposalGs,2,3,{year=-770,month=1}))
    Family.ensure(proposalGs,{year=-770,month=5})
    assert(not pp[2].pendingMarriageId and not Actions.proposal(proposalGs,pp[3]),"过期婚配锁死")
    assert(Actions.proposeMarriage(proposalGs,2,3,{year=-770,month=5}))
    Family.archive(proposalGs,pp[3],{year=-770,month=5})
    assert(not pp[2].pendingMarriageId,"亡故对象锁死提议")
    local legacy={factions={[1]={id=1,capitalId=7,characters={
        {id=1,parentId=2,motherId=3,age=5,alive=true,factionId=1,name="幼子"},
        {id=2,age=30,alive=true,factionId=1,name="父"},
        {id=3,age=30,alive=true,factionId=1,name="母"},
    }}},provinces={[7]={id=7,ownerId=1}}}
    Family.ensure(legacy)
    assert(Family.live(legacy,1).householdId==Family.live(legacy,2).householdId,"旧档顺序使儿童独居")
    legacy.factions[1].characters[2].parentId=3
    legacy.factions[1].characters[2].motherId=nil
    Family.ensure(legacy)
    assert(Family.live(legacy,1).houseId==Family.live(legacy,3).houseId,"多代旧档宗族随ID顺序断裂")
    Family.ensure(legacy)
    assert(Family.live(legacy,1).houseId==Family.live(legacy,3).houseId,"再次ensure覆盖多代归属")
    -- 母系亲属跨宗族仍承担责任；同月只一笔，不强拿子女钱包。
    local mg, mp=fixture()
    mg.playerCharacterId=1
    mp[2].motherId=mp[3].id
    mp[3].personal.gold=10
    mp[3].personal.personality.responsibility=80
    local maternal=ai.processMonth(mg,{year=-770,month=1})
    assert(maternal.support==1 and mp[2].personal.gold==0.5,"异宗母亲不能资助亲生子女")
    -- 直系禁婚不限制四代；已知第五代后裔依然拒绝。
    local dg, dp=fixture()
    dp[1].isRuler=false;dp[1].spouseId=nil;dp[1].gender="男"
    local previous=dp[1]
    for generation=1,5 do
        local other={id=100+generation*2,name="独立创始人",gender="女",age=30,alive=true,factionId=1,ancestryKnown=true}
        local descendant={id=101+generation*2,name="后代",gender=generation==5 and "女" or "男",age=20,alive=true,factionId=1,parentId=previous.id,motherId=other.id}
        dg.factions[1].characters[#dg.factions[1].characters+1]=other
        dg.factions[1].characters[#dg.factions[1].characters+1]=descendant
        previous=descendant
    end
    Family.ensure(dg)
    assert(not Family.canMarry(dg,dp[1],previous),"第五代直系后裔漏过禁婚")
    local moved, movers=fixture()
    assert(Actions.authorizeWork(moved,1,4.5))
    assert(Actions.startWork(moved,2))
    local movedChar=movers[2]
    table.remove(moved.factions[1].characters,2)
    movedChar.factionId=2
    moved.factions[2]={id=2,alive=true,characters={movedChar}}
    Family.ensure(moved)
    Actions.settle(moved,{year=-770,month=2})
    assert(not movedChar.personal.taskId,"迁籍后继续领原国本地合同工资")
    close(moved.familyState.programs["1:7"].balance,4.5)
    -- 同户工资先结再判自学生计，不让tasks的pairs/JSON顺序影响资格。
    local wageFirst,wfp=fixture()
    assert(Actions.proposeMarriage(wageFirst,2,3))
    assert(Actions.respondMarriage(wageFirst,3,true))
    assert(Actions.authorizeWork(wageFirst,1,4.5))
    assert(Actions.startWork(wageFirst,2))
    wfp[3].personal.gold=3
    assert(Actions.startStudy(wageFirst,3))
    wfp[3].personal.gold=0.5
    Actions.settle(wageFirst,{year=-770,month=2})
    assert(Family.task(wageFirst,wfp[3]) and Family.task(wageFirst,wfp[3]).progress==1,"同户月工资尚未到账就取消学习")
    local noPlace={factions={[1]={id=1,alive=false,characters={{id=1,name="无地人物",age=25,gender="男",alive=true,factionId=1}}}},provinces={}}
    Family.ensure(noPlace)
    assert(not Actions.hasWork(noPlace,Family.live(noPlace,1)),"无地人物获得劳务")
    assert(ai.processMonth(noPlace,{year=-770,month=1}).visited==1,"无地点月结未安全覆盖")
    print("[FamilyValidation] ALL PASS：婚育/家谱/资金/冷却/持续任务/JSON/监听/AI/过期迁移/母系/五代/迁籍/无地")
end
function Start()
    local ok,err=pcall(run)
    if not ok then print("[FamilyValidation] FAIL："..tostring(err)) end
    engine:Exit()
end
