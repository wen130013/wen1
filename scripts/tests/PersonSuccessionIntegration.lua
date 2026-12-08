-- 第三批真实main/UI/年与月/Save→ContinueGame：不预清Time、不写十槽。
-- 无截图模式；headless ALL PASS不是手机/模态真实输入/像素或长局验收。
local GS = require("core.GameState")
local Context = require("core.PlayerContext")
local Family = require("systems.FamilySystem")
local Succ = require("systems.PersonSuccession")
local CS = require("systems.CharacterSystem")
local Leader = require("systems.LeaderSystem")
local Prof = require("systems.ProfessionSystem")
local Actions = require("systems.FamilyActions")
local Finance = require("systems.LocalFinance")
local Time = require("core.TimeSystem")
local GameUI = require("ui.GameUI")
local UI = require("urhox-libs/UI")
local Panel = require("ui.panels.PersonSuccessionPanel")
local ProfessionPanel = require("ui.panels.ProfessionPanel")
local Save = require("save.SaveManager")
require("main")
local gameStart = Start
local frames, done, assertions, passed, failed = 0, false, 0, 0, 0
---@type table<string, any>
local fixture = {}
---@type table<string, any>
local slotsBefore = {}
local function expect(ok, why) assertions=assertions+1; assert(ok,why) end
local function near(a,b,why) expect(type(a)=="number" and math.abs(a-b)<1e-6,(why or "数值不符").." actual="..tostring(a).." expected="..tostring(b)) end
local function copy(t) return cjson.decode(cjson.encode(t)) end
local function key(id) return string.format("%.0f",id) end
local function equal(a,b,path)
    path=path or "state"
    if type(b)~="table" then if type(b)=="number" then near(a,b,path) else expect(a==b,path.."字段不符") end; return end
    expect(type(a)=="table",path.."非table")
    for k,v in pairs(b) do equal(a[k],v,path.."."..tostring(k)) end
    for k in pairs(a) do expect(b[k]~=nil,path.."多字段"..tostring(k)) end
end
local function case(name,fn)
    local before=assertions; local ok,err=xpcall(fn,debug.traceback)
    if ok then passed=passed+1; print(string.format("[PersonSuccessionIntegration] PASS %s (%d assertions)",name,assertions-before))
    else failed=failed+1; print("[PersonSuccessionIntegration] FAIL "..name..": "..tostring(err)) end
end
local function slotSnapshot()
    local paths={"save.json","save_last.txt","saves/legacy_migrated.flag"}
    for i=1,10 do paths[#paths+1]="saves/slot_"..i..".json" end
    local out={}
    for _,path in ipairs(paths) do
        if fileSystem:FileExists(path) then
            local file=File(path,FILE_READ); assert(file and file:IsOpen(),"无法只读槽"..path)
            out[path]={size=file.size,text=file:ReadString()}; file:Dispose()
        else out[path]=false end
    end
    return out
end
local function person(id) return assert(Family.live(GS,id),"当前真实人物不存在"..tostring(id)) end
---@return PersonSuccessionWidgets
local function widgets() return assert(GameUI.refs.successionWidgets,"接续UI未挂当前树") --[[@as PersonSuccessionWidgets]]
end
---@return ProfessionPanelWidgets
local function profession() return assert(GameUI.refs.professionWidgets,"职业UI缺失") --[[@as ProfessionPanelWidgets]]
end
local function refresh()
    widgets().lastRefresh=-math.huge; Panel.refresh(GameUI.refs,GS)
    profession().lastRefresh=-math.huge; ProfessionPanel.refresh(GameUI.refs,GS)
    GameUI.update(GS,Time)
end
local function show() GameUI.showSelfPanel(); refresh(); UI.Layout() end
local function bind(id) expect(GS.setPlayerCharacter(id),"不能绑定真实人物"..tostring(id)); show() end
---@param b Button
local function click(b) expect(b and type(b.props.onClick)=="function","实际按钮不存在"); b:OnClick(nil) end
---@param d Dropdown
local function choose(d,id)
    local selected
    for _,option in ipairs(d.props.options or {}) do if option.value==id then selected=option; break end end
    expect(selected~=nil,"真实下拉缺候选"..tostring(id)); d:Open(); d:SelectOption(selected)
    expect(d:GetValue()==id and not d:IsOpen(),"真实下拉未选择/关闭")
end
local function reset()
    ContinueGame(copy(fixture.seed)) -- 不Time.init、listSlots、save/load或迁移玩家槽
    Time.pause(); show()
end
local function die(id)
    local c=person(id); Family.archive(GS,c,Time.getState())
    for _,f in pairs(GS.factions) do
        for _,list in ipairs({f.characters or {},f.consorts or {}}) do
            for i=#list,1,-1 do if list[i].id==id then table.remove(list,i) end end
        end
    end
    Family.ensure(GS,Time.getState()); CS.rebuildIndex(GS)
    return c
end
local function estate(c) return assert(GS.successionState.estates[key(c.id)..":"..key(c.deathMonth)],"无真实死亡estate") end
local function state()
    local national,private={},{ }
    for fid,f in pairs(GS.factions) do national[key(fid)]={gold=f.gold,food=f.food} end
    for _,c in ipairs(Family.people(GS,true)) do private[key(c.id)]=copy(c.personal) end
    return {succession=copy(Succ.ensure(GS)),family=copy(GS.familyState),private=private,national=national,
        localFinance=copy(GS.localFinanceState),actor=GS.playerCharacterId,selected=GS.playerPublicAccountId}
end
local function withRandom(value,fn)
    local raw=math.random
    math.random=function(a,b) if a==nil then return value end; return b and math.floor((a+b)/2) or 1 end
    local ok,err=xpcall(fn,debug.traceback); math.random=raw; assert(ok,err)
end
local function setup()
    expect(os.getenv("SHOT_MODE")=="1","必须真实main SHOT_MODE=1")
    Family.ensure(GS,Time.getState()); Succ.ensure(GS); Time.pause()
    local best,actors=nil,{}
    for _,f in pairs(GS.factions) do
        local list={}
        if f.alive~=false and #(f.provinces or {})>2 then
            for _,c in ipairs(Family.people(GS)) do
                if c.factionId==f.id and c.id~=f.leaderId and (c.age or 0)>=18 and #Succ.candidates(GS,c.id)==0 then list[#list+1]=c end
            end
        end
        if #list>#actors then best,actors=f,list end
    end
    expect(best~=nil and #actors>=5,"真实现有国无五个无后代成人fixture")
    table.sort(actors,function(a,b) return a.id<b.id end)
    fixture.fid,fixture.rulerId,fixture.pid=best.id,best.leaderId,best.provinces[1]
    fixture.a,fixture.b,fixture.c,fixture.d,fixture.e=actors[1].id,actors[2].id,actors[3].id,actors[4].id,actors[5].id
    for i,id in ipairs({fixture.a,fixture.b,fixture.c,fixture.d,fixture.e}) do
        local c=person(id); c.parentId,c.motherId,c.childIds=nil,nil,nil
        c.isRuler,c.posts,c.training_=nil,nil,nil
        c.age=({50,30,25,22,8})[i]; c.gender=i==4 and "女" or "男"
        c.birthMonth=Family.month(Time.getState())-c.age*12
        -- fixture给五人独立明确家庭；从原home只移本人ID，原共有金不搬不清，
        -- 避免同一个真实活人留在旧/新两home而被月生活重复结算。
        local oldHome=Family.household(GS,c)
        if oldHome then
            for j=#oldHome.members,1,-1 do if oldHome.members[j]==id then table.remove(oldHome.members,j) end end
            if oldHome.headId==id then oldHome.headId=oldHome.members[1] end
        end
        c.householdId,c.houseId="succ-test-home:"..key(id),"succ-test-house:"..key(id)
        c.familyHomeDerived,c.familyHouseDerived=false,false
        c.personal.gold=({17.25,3,4,5,2})[i]; c.personal.goods={grain=i==1 and 4 or 0}
        c.personal.provinceId=fixture.pid; c.personal.taskId=nil; c.personal.preferredSuccessorId=nil
        c.personal.personality.responsibility=50
    end
    person(fixture.b).parentId=fixture.a
    person(fixture.c).parentId,person(fixture.d).parentId=fixture.b,fixture.b
    person(fixture.e).motherId=fixture.d
    best.gold,best.food=2000,1000
    GS.mortalityEnabled=false
    Family.ensure(GS,Time.getState()); CS.rebuildIndex(GS)
    bind(fixture.a)
    fixture.seed=copy(Save.collect(GS,Time.getState()))
    expect(fixture.seed.successionState~=nil,"collect未保存接续根")
    print(string.format("[PersonSuccessionIntegration] FIXTURE nation=%d ruler=%d A=%d B=%d C=%d D=%d E=%d province=%d",
        fixture.fid,fixture.rulerId,fixture.a,fixture.b,fixture.c,fixture.d,fixture.e,fixture.pid))
end
local function uiCases()
    case("01 实际树/小屏滚动/后代choice不bind不授资产",function()
        local r,w=GameUI.refs,widgets()
        expect(r.rootPanel:FindById("personSuccessionPanel")==w.panel,"不是当前实际UI树")
        expect(r.rootPanel:FindById("succession_prefer")==w.buttons.prefer,"不是真实预选按钮")
        local before=state(); choose(w.choice,fixture.d)
        equal(state(),before,"仅选候选不得操作资产/身份")
        UI.Layout(); r.selfScroll:UpdateContentSize(); r.selfScroll:ScrollToTop()
        local target=w.buttons.clear:GetAbsoluteLayoutForHitTest(); local view=r.selfScroll:GetAbsoluteLayoutForHitTest()
        r.selfScroll:SetScroll(0,math.max(0,target.y-view.y-8))
        local after=w.buttons.clear:GetAbsoluteLayoutForHitTest()
        expect(after.y>=view.y-1 and after.y+after.h<=view.y+view.h+1,"小屏真实scroll不能完整看清预选按钮")
        expect(GameUI.isPointOverPanel(view.x+view.w/2,view.y+view.h/2),"接续self黑框raw guard漏报")
        r.selfScroll:ScrollToTop()
    end)
    case("02 真预选确认与clear显式nil/不送王位公职",function()
        reset(); local originalGold=person(fixture.a).personal.gold
        choose(widgets().choice,fixture.d); click(widgets().buttons.prefer)
        expect(person(fixture.a).personal.preferredSuccessorId==fixture.d,"确认未保存真实后代preference")
        expect(GS.playerCharacterId==fixture.a and GS.factions[fixture.fid].leaderId==fixture.rulerId,"预选自动切人物/王位")
        near(person(fixture.a).personal.gold,originalGold,"预选花钱/送私产")
        expect(not widgets().buttons.clear:IsDisabled(),"已预选clear实际disabled")
        click(widgets().buttons.clear)
        expect(person(fixture.a).personal.preferredSuccessorId==nil,"clear andnil or旧值陷阱未清")
        expect(GS.playerCharacterId==fixture.a and GS.playerFactionId==nil,"清preference改变角色/夺权")
    end)
    case("03 后代下拉open真实scroll冻结/职业六choice联动/换人close",function()
        reset(); local w=widgets(); w.choice:Open(); w.choice.scrollOffset_=1
        local options=w.choice.props.options; person(fixture.e).name="改名孙"
        refresh(); expect(w.choice:IsOpen() and w.choice.scrollOffset_==1 and w.choice.props.options==options,"接续展开被重设候选/滚动")
        w.choice:Close(); refresh(); expect(w.choice.props.options~=options,"关闭后未补刷新新候选")
        local after=w.choice.props.options
        for _,field in ipairs({"roleChoice","targetChoice","provinceChoice","teacherChoice","destinationChoice","inspectActorChoice"}) do
            local d=profession()[field]; d:Open(); refresh()
            expect(w.choice.props.options==after,"其他职业下拉展开时重设接续候选"); d:Close()
        end
        w.choice:Open(); bind(fixture.b)
        expect(not w.choice:IsOpen() and widgets().actorId==fixture.b,"换人旧接续choice未关")
    end)
    case("04 stale回调当前身份/旁观不代preference",function()
        reset(); choose(widgets().choice,fixture.d); local button=widgets().buttons.prefer
        expect(GS.setPlayerCharacter(fixture.b)) -- 不先refresh，真实旧回调须重验
        button.props.onClick(button,nil)
        expect(person(fixture.a).personal.preferredSuccessorId==nil and person(fixture.b).personal.preferredSuccessorId==nil,"旧回调替任何人预选")
        bind(nil); button.props.onClick(button,nil)
        expect(GS.playerCharacterId==nil and person(fixture.a).personal.preferredSuccessorId==nil,"旁观旧回调代选")
    end)
    case("05 两代真实死亡接续/私金粮清0/公款不串",function()
        reset(); local national=GS.factions[fixture.fid].gold
        choose(widgets().choice,fixture.b); click(widgets().buttons.prefer)
        local a=die(fixture.a); Succ.process(GS,Time.getState()); show()
        expect(GS.playerCharacterId==fixture.b and GS.factions[fixture.fid].leaderId==fixture.rulerId,"个人死亡被绑新君")
        near(person(fixture.b).personal.gold,20.25); near(person(fixture.b).personal.goods.grain,4)
        near(a.personal.gold,0); near(a.personal.goods.grain,0)
        choose(widgets().choice,fixture.d); click(widgets().buttons.prefer)
        local b=die(fixture.b); Succ.process(GS,Time.getState()); show()
        expect(GS.playerCharacterId==fixture.d and GS.playerFactionId==nil,"第二代preferred未接/世袭国政")
        near(person(fixture.d).personal.gold,25.25); near(person(fixture.d).personal.goods.grain,4)
        near(b.personal.gold,0); near(GS.factions[fixture.fid].gold,national)
        expect(estate(a).heirId==fixture.b and estate(b).heirId==fixture.d,"两代estate丢原heir")
        expect(widgets().resultLine:GetText():find("接续个人身份",1,true)~=nil,"真实UI未显已发生接续结果")
        local before=state(); Succ.process(GS,Time.getState()); equal(state(),before,"同月接续重复")
    end)
    case("06 无后代旁观/真实main持续phase/未分配台账",function()
        reset(); bind(fixture.c)
        local c=die(fixture.c); Succ.process(GS,Time.getState()); show()
        expect(GS.playerCharacterId==nil and GS.playerFactionId==nil and GS.phase=="playing","无后代没旁观/世界phase停止")
        near(c.personal.gold,0); near(estate(c).remainingGold,4)
        expect(estate(c).status=="unallocated" and widgets().estateLine:GetText():find("4.00",1,true),"未分配不在真实唯一余额UI")
        expect(widgets().buttons.prefer:IsDisabled() and widgets().buttons.clear:IsDisabled(),"旁观接续按钮仍活")
        local original,calls=Time.update,0
        Time.update=function(dt) calls=calls+1; return original(dt) end
        local ok,err=xpcall(function() HandleUpdate("Update",fixture.eventData) end,debug.traceback)
        Time.update=original; assert(ok,err)
        expect(calls==1 and GS.phase=="playing","真实main FrameLoop旁观phase不推进时间入口")
        fixture.spectator=copy(Save.collect(GS,Time.getState()))
    end)
    case("07 带正式死者三副本真实ContinueGame只继承一次",function()
        reset(); local a=die(fixture.a); local saved=copy(Save.collect(GS,Time.getState()))
        saved.playerCharacterRecord=copy(a)
        local source=saved.factions[key(fixture.fid)] or saved.factions[fixture.fid]
        source.characters[#source.characters+1]=copy(a)
        ContinueGame(copy(saved)); Time.pause(); show()
        expect(GS.playerCharacterId==fixture.b,"Loader死档未接真正后代")
        near(person(fixture.b).personal.gold,20.25,"record/亡档/旧活表副本二发资产")
        local dead=GS.familyState.deceased[key(fixture.a)]; near(dead.personal.gold,0); near(dead.personal.goods.grain,0)
        local collected=copy(Save.collect(GS,Time.getState())); ContinueGame(copy(collected)); Time.pause(); show()
        expect(GS.playerCharacterId==fixture.b,"第二Load被原receipt重绑")
        near(person(fixture.b).personal.gold,20.25); equal(GS.successionState,collected.successionState,"已接收据JSON")
    end)
    case("08 旧缺/空succroot不沿前局/坏记录无archive不造钱",function()
        reset(); local invalid=copy(fixture.seed)
        invalid.playerCharacterId=987654321
        invalid.playerCharacterRecord={id=987654321,alive=false,factionId=fixture.fid,personal={gold=555,goods={grain=444}}}
        invalid.successionState=nil
        ContinueGame(invalid); Time.pause(); show()
        expect(GS.playerCharacterId==nil and GS.playerFactionId==nil,"坏ID加载绑新王/保持死扮演")
        expect(next(GS.successionState.estates)==nil and next(GS.successionState.playerReceipts)==nil,"坏record伪造遗产")
        near(person(fixture.b).personal.gold,3,"坏record555发后代")
        reset(); local a=die(fixture.a); Succ.process(GS,Time.getState())
        expect(estate(a).heirId==fixture.b,"旧前局污染前提失败")
        local empty=copy(fixture.seed); empty.successionState={}
        ContinueGame(empty); Time.pause(); show()
        expect(next(GS.successionState.estates)==nil and next(GS.successionState.playerReceipts)==nil,"明确空根沿前局")
        expect(GS.playerCharacterId==fixture.a,"旧空根误接前局后代"); near(person(fixture.a).personal.gold,17.25)
    end)
    case("09 真实UI幼主/摄政政策与供货/16亲政18生活",function()
        reset(); local f=GS.factions[fixture.fid]; local child=person(fixture.e)
        person(fixture.a).age=40; person(fixture.a).management,person(fixture.a).diplomacy,person(fixture.a).military=10,10,10
        person(fixture.a).learning,person(fixture.a).intrigue=10,10
        expect(CS.applySuccession(GS,f.id,child)==child); CS.processRegency(GS)
        expect(Context.actualGovernor(GS,f.id)~=nil,"真实幼主无有效摄政")
        bind(child.id); expect(GS.playerFactionId==nil and not Context.canAct(GS,"政策",f.id),"幼主本人有全国权")
        expect(profession().buttons.authorizeInspect:IsDisabled(),"幼主UI职责供货越权")
        expect(not Actions.authorizeWork(GS,child.id,15,Time.getState()),"幼主直接家庭供货越权")
        local governor=assert(Context.actualGovernor(GS,f.id)); bind(governor.id)
        expect(GS.playerFactionId==f.id,"摄政实际玩家没国政")
        expect(Actions.authorizeWork(GS,governor.id,15,Time.getState()),"摄政劳务供货与权限不一致")
        person(fixture.c).posts={minister=true}; Family.ensure(GS,Time.getState()); refresh()
        choose(profession().provinceChoice,fixture.pid); choose(profession().inspectActorChoice,fixture.c)
        expect(not profession().buttons.authorizeInspect:IsDisabled(),"真实摄政UI巡查授权disabled")
        local before=f.gold; click(profession().buttons.authorizeInspect)
        expect(GS.familyState.professions.duties["duty:"..key(fixture.c)..":"..key(fixture.pid)]~=nil,"摄政按钮未建立真职责")
        near(f.gold,before,"授权职责替官员start立即扣工资")
        child.age=16; CS.processRegency(GS); bind(child.id)
        expect(f.regentId==nil and GS.playerFactionId==f.id,"16亲政不撤摄政/无权")
        near(Family.cost(GS,Family.household(GS,child)),0.25,"16家庭生活误成人价")
        expect(not Actions.startWork(GS,child.id,Time.getState()),"16家庭劳务误成年")
        expect(not Context.isGovernor(GS,governor),"旧摄政亲政后仍有权")
    end)
end
local function persistenceCases()
    case("10 真实collect两次ContinueGame自然月/监听不清/遗产幂等",function()
        reset(); local a=die(fixture.a); Succ.process(GS,Time.getState())
        expect(GS.playerCharacterId==fixture.b); Actions.settle(GS,Time.getState())
        local saved=copy(Save.collect(GS,Time.getState()))
        local witness=0; local function monthWitness() witness=witness+1 end; Time.on("month",monthWitness)
        local rawMonth,rawSucc,rawActions,rawAI=OnNewMonth,Succ.process,Actions.settle,require("systems.PersonAI").processMonth
        local monthCalls,succCalls,actionCalls,aiCalls=0,0,0,0
        _G.OnNewMonth=function(t) monthCalls=monthCalls+1; return rawMonth(t) end
        Succ.process=function(g,t) succCalls=succCalls+1; return rawSucc(g,t) end
        Actions.settle=function(g,t) actionCalls=actionCalls+1; return rawActions(g,t) end
        require("systems.PersonAI").processMonth=function(g,t) aiCalls=aiCalls+1; return rawAI(g,t) end
        local ok,err=xpcall(function()
            for round=1,2 do
                local old=widgets(); ContinueGame(copy(saved)); Time.pause(); show()
                expect(widgets()~=old,"Loader没新接续UI树"); expect(GS.playerCharacterId==fixture.b,"读档原死receipt抢重绑")
                equal(GS.successionState,saved.successionState,"Load"..round.."estate")
                local before=state(); Succ.process(GS,Time.getState()); equal(state(),before,"已分配死产重复")
                near(GS.familyState.deceased[key(a.id)].personal.gold,0)
                monthCalls,succCalls,actionCalls,aiCalls=0,0,0,0
                local t,w=Time.getState(),witness; local money=person(fixture.b).personal.gold
                local grain=person(fixture.b).personal.goods.grain or 0
                Time.restore({year=t.year,month=t.month,day=30,hour=23,speedIndex=1,paused=false})
                local _,_,speed=Time.getSpeed(); withRandom(1,function() Time.update(1.01/speed) end); Time.pause()
                expect(Family.month(Time.getState())==Family.month(t)+1 and Time.getState().day==1 and Time.getState().hour==0,"不是自然恰好一月")
                expect(monthCalls==1 and succCalls==1 and actionCalls==1 and aiCalls==1 and witness==w+1,
                    string.format("Load%d counts month=%d succ=%d actions=%d ai=%d witness=%d",round,monthCalls,succCalls,actionCalls,aiCalls,witness-w))
                near(person(fixture.b).personal.gold,money-0.5+(grain>=1 and 0.1 or 0),"普通玩家单次生活含实际私粮0.1/遗产不得二发")
                near(person(fixture.b).personal.goods.grain,grain-(grain>=1 and 1 or 0),"自然月真实私粮消费次数")
                equal(GS.successionState,saved.successionState,"下月estate不能重复")
                expect(GS.playerCharacterId==fixture.b and GS.phase=="playing","下一月世界停止/玩家被换")
                equal(slotSnapshot(),slotsBefore,"Load"..round.."十槽")
                saved=copy(Save.collect(GS,Time.getState()))
            end
        end,debug.traceback)
        _G.OnNewMonth,Succ.process,Actions.settle=rawMonth,rawSucc,rawActions
        require("systems.PersonAI").processMonth=rawAI; Time.off("month",monthWitness); Time.pause(); assert(ok,err)
    end)
    case("11 Bootstrap+Loader真实自然年chain一次/亡国活人增龄",function()
        -- 初次进入main留下的是Bootstrap真实year监听；使用当前Loader真实替换后的同owner链。
        reset(); local f=GS.factions[fixture.fid]; f.alive=false
        local a,b=person(fixture.a),person(fixture.b); local ageA,ageB=a.age,b.age
        local rawCS,rawLeader,rawSucc=CS.processYear,Leader.processYear,Succ.process
        local csCalls,leaderCalls,succCalls,witness=0,0,0,0
        CS.processYear=function(g,t) csCalls=csCalls+1; return rawCS(g,t) end
        Leader.processYear=function(g,t) leaderCalls=leaderCalls+1; return rawLeader(g,t) end
        Succ.process=function(g,t) succCalls=succCalls+1; return rawSucc(g,t) end
        local function yearWitness() witness=witness+1 end; Time.on("year",yearWitness)
        local ok,err=xpcall(function()
            Time.restore({year=-770,month=12,day=30,hour=23,speedIndex=1,paused=false})
            local _,_,speed=Time.getSpeed(); withRandom(1,function() Time.update(1.01/speed) end); Time.pause()
            expect(csCalls==1 and leaderCalls==1 and witness==1,"Loader年链重复/漏年度")
            expect(succCalls==2,"真实年末与接续月首补偿不是各一次")
            expect(a.age==ageA+1 and b.age==ageB+1,"亡国alive人物年增龄缺失/双增")
            expect(a.alive~=false and b.alive~=false and next(GS.successionState.estates)==nil,"亡国自动分活人遗产")
            expect(GS.phase=="playing" and GS.playerCharacterId==fixture.a and GS.playerFactionId==nil,"亡国持续世界/身份停算")
        end,debug.traceback)
        CS.processYear,Leader.processYear,Succ.process=rawCS,rawLeader,rawSucc; Time.off("year",yearWitness); Time.pause(); assert(ok,err)
    end)
    case("12 旁观已分配/未分配两次读档不重绑",function()
        expect(fixture.spectator~=nil,"无后代旁观fixture未完成")
        for _=1,2 do
            ContinueGame(copy(fixture.spectator)); Time.pause(); show()
            expect(GS.playerCharacterId==nil and GS.playerFactionId==nil and GS.phase=="playing","保存旁观重绑新君/停止世界")
            local before=state(); Succ.process(GS,Time.getState()); equal(state(),before,"旁观receipt/未分配二发")
            near(GS.familyState.deceased[key(fixture.c)].personal.gold,0)
            local r=GS.successionState.estates[key(fixture.c)..":"..key(GS.familyState.deceased[key(fixture.c)].deathMonth)]
            near(r.remainingGold,4,"未分配读档丢钱")
        end
    end)
end
local function run()
    case("00 真实main/现有真人谱系fixture",setup)
    if fixture.seed then uiCases(); persistenceCases() else failed=failed+1; print("[PersonSuccessionIntegration] SKIP 后续fixture未成立") end
    case("13 全程十槽/最近/旧迁移只读无变化",function() equal(slotSnapshot(),slotsBefore,"玩家槽") end)
    print(string.format("[PersonSuccessionIntegration] RESULT passed=%d failed=%d assertions=%d",passed,failed,assertions))
    print("[PersonSuccessionIntegration] NOT TESTED 手机/长局/像素截图/真实模态输入；不构建，不写玩家槽")
    if failed==0 then print("[PersonSuccessionIntegration] ALL PASS") else print("[PersonSuccessionIntegration] FAILED exit0不是通过") end
end
function Start()
    slotsBefore=slotSnapshot(); gameStart(); SubscribeToEvent("Update","HandlePersonSuccessionIntegration")
end
---@param eventType string
---@param eventData UpdateEventData
function HandlePersonSuccessionIntegration(eventType,eventData)
    if done then return end; frames=frames+1; if frames<18 then return end
    done=true; fixture.eventData=eventData
    local ok,err=xpcall(run,debug.traceback)
    if not ok then print("[PersonSuccessionIntegration] FAIL HARNESS "..tostring(err)) end
    engine:Exit()
end
