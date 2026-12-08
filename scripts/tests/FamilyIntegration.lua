-- 真实入口家族专项：UI按钮、AI、内存JSON读档与一次月结；不覆盖用户槽。
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local PersonAI = require("systems.PersonAI")
local GS = require("core.GameState")
local CS = require("systems.CharacterSystem")
local Time = require("core.TimeSystem")
local UI = require("ui.GameUI")
local Save = require("save.SaveManager")
require("main")
local originalStart = Start
local frames, done = 0, false

local function copy(t) return cjson.decode(cjson.encode(t)) end
local function run()
    Family.ensure(GS)
    Time.pause()
    local ruler = Family.live(GS,GS.playerCharacterId)
    assert(ruler,"开局未绑定人物")
    local f = GS.factions[ruler.factionId]
    local ordinary, spouse
    for _, c in ipairs(f.characters) do
        if c.id~=ruler.id and c.gender=="男" and (c.age or 0)>=18 and not ordinary then ordinary=c end
        if c.gender=="女" and (c.age or 0)>=18 and not spouse then spouse=c end
    end
    assert(ordinary and spouse,"新局缺普通成年男女互动对象")
    -- 测试fixture明确清职位、设压力，避免国家AI随机任命混入本专项。
    ordinary.posts=nil;ordinary.isRuler=false
    ordinary.personal.stress=0
    UI.showSelfPanel();UI.update(GS,Time.getState())
    local w=UI.refs.familyWidgets
    assert(w and w.summary:GetText():find("家庭"),"家族面板未接入")
    local oldGold=f.gold
    w.buttons.authorize.props.onClick()
    assert(math.abs(f.gold-(oldGold-15))<0.00001,"国君预算按钮未真扣原国库")
    assert(GS.setPlayerCharacter(ordinary.id))
    UI.update(GS,Time.getState())
    w.buttons.work.props.onClick()
    local taskId=ordinary.personal.taskId
    assert(taskId and Family.task(GS,ordinary).kind=="work","普通人物按钮未接受合同")
    local t=Time.getState();t.month=t.month+1
    local result=PersonAI.processMonth(GS,t)
    assert(result.visited>0 and Family.task(GS,ordinary).progress==1,"玩家已接受任务未结算")
    assert(math.abs(ordinary.personal.gold-1)<0.00001,"玩家工资扣生活后不是1金")
    local before=ordinary.personal.gold
    assert(PersonAI.processMonth(GS,t).duplicate,"同月AI未去重")
    assert(ordinary.personal.gold==before,"同月AI双工资")
    assert(ordinary.personal.taskId==taskId,"AI替玩家换任务")
    -- AI可能已经向这名女性提婚：先真实拒绝待答复提议再设置专项配对。
    for _, c in ipairs({ordinary,spouse}) do
        if Actions.proposal(GS,c) then Actions.respondMarriage(GS,c.id,false,t) end
        if c.pendingMarriageId then Actions.respondMarriage(GS,c.pendingMarriageId,false,t) end
        c.personal.lastMarriageProposal=nil
    end
    assert(Actions.proposeMarriage(GS,ordinary.id,spouse.id,t))
    -- 主角收到提议必须亲自答复，不被AI自动同意。
    Actions.respondMarriage(GS,spouse.id,false,t)
    ordinary.personal.lastMarriageProposal=nil
    spouse.personal.lastMarriageProposal=nil
    assert(Actions.proposeMarriage(GS,spouse.id,ordinary.id,t))
    t.month=t.month+1
    PersonAI.processMonth(GS,t)
    assert(not ordinary.spouseId and Actions.proposal(GS,ordinary),"AI擅自同意玩家婚配")
    UI.update(GS,t)
    w.buttons.accept.props.onClick()
    assert(ordinary.spouseId==spouse.id and spouse.spouseId==ordinary.id,"玩家同意按钮未成立婚配")
    local child=CS.bearChild(GS,f,ordinary,spouse,t)
    assert(child and child.id~=ordinary.id and child.id~=ruler.id,"真实出生ID碰撞")
    Family.archive(GS,child,t)
    for i=#f.characters,1,-1 do if f.characters[i].id==child.id then table.remove(f.characters,i) end end
    local data=copy(Save.collect(GS,t))
    local paidBefore=ordinary.personal.gold
    local counter=0
    local oldMonth=PersonAI.processMonth
    PersonAI.processMonth=function(g,time) counter=counter+1;return oldMonth(g,time) end
    ContinueGame(data)
    ContinueGame(copy(data)) -- 不预先Time.init：覆盖真实重复读档监听替换。
    ordinary=Family.live(GS,ordinary.id)
    assert(ordinary and ordinary.personal.taskId==taskId,"真实读档任务丢失")
    assert(Family.find(GS,child.id).alive==false and CS.getById(GS,child.id).parentId==ordinary.id,"真实读档亡故祖先丢失")
    assert(Family.live(GS,spouse.id).spouseId==ordinary.id,"真实读档婚配丢失")
    PersonAI.processMonth(GS,t)
    assert(ordinary.personal.gold==paidBefore,"读档同月重复发工资")
    counter=0
    Time.restore({year=t.year,month=t.month,day=30,hour=23,speedIndex=1,paused=false})
    Time.update(1)
    assert(counter==1,"重复ContinueGame导致月监听多次结算")
    PersonAI.processMonth=oldMonth
    Time.pause()
    UI.showSelfPanel();UI.update(GS,Time.getState())
    local fresh=UI.refs.familyWidgets
    fresh.lastRefresh=-math.huge
    require("ui.panels.FamilyPanel").refresh(UI.refs,GS)
    assert(fresh.kin:GetText():find("已亡故"),"亡故子女面板未显示")
    fresh.target:Open();fresh.target.scrollOffset=9
    fresh.lastRefresh=-math.huge
    require("ui.panels.FamilyPanel").refresh(UI.refs,GS)
    assert(fresh.target.scrollOffset==9,"展开互动下拉被刷新重置")
    fresh.target:Close()
    print("[FamilyIntegration] ALL PASS：真实UI/玩家任务/AI/婚配/亡故JSON/两次ContinueGame/单月监听")
end
function Start()
    originalStart()
    SubscribeToEvent("Update","HandleFamilyIntegration")
end
function HandleFamilyIntegration()
    frames=frames+1
    if done or frames<18 then return end
    done=true
    local ok,err=pcall(run)
    if not ok then print("[FamilyIntegration] FAIL："..tostring(err)) end
    engine:Exit()
end
