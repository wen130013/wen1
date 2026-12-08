-- 正式人物交流的运行时会话模型；无 UI、无持久化、无免费钱包/关系重置。
-- 沿用 Demo 的状态接口；所有真实效果只经 FamilyActions，显示刷新不得注册/初始化人物。
local Family = require("systems.FamilySystem")
local Actions = require("systems.FamilyActions")
local Config = require("data.FamilyConfig")
local Context = require("core.PlayerContext")
local Professions = require("systems.ProfessionSystem")
local Time = require("core.TimeSystem")

---@class ConversationSessionDeps
---@field world fun():table|nil
---@field current fun():boolean
---@field onChanged (fun())|nil 仅成功的真实事务通知；普通交谈/刷新/关闭不通知

---@class ConversationBinding
---@field world table
---@field factions table
---@field actorId number
---@field actor table
---@field targetId number
---@field target table
---@field epoch number

---@class ConversationToken
---@field owner table 仅运行时标记，不得持久化
---@field session number
---@field revision number

---@class ConversationOption
---@field id string
---@field label string
---@field enabled boolean
---@field reason string
---@field needsConfirm boolean

---@class ConversationSession
---@field phase string
---@field pending string
---@field deps ConversationSessionDeps
---@field binding ConversationBinding|nil
---@field playerGold number|nil 非法钱包显示为资料异常，绝不修补真实余额
---@field targetGold number|nil
---@field opinion number|nil 目标对我
---@field ownOpinion number|nil 我对目标
local Session = {}
Session.__index = Session
Session.HISTORY_LIMIT = 40

local DEFINITIONS = {
    { id = "greet", label = "问候", text = "近来可好？" },
    { id = "news", label = "询问近况", text = "最近在何处，做些什么？" },
    { id = "care", label = "关怀", text = "奔波辛苦，也请多保重。" },
    { id = "support", label = "资助1金", text = "这1金赠你，愿能有所帮助。" },
    { id = "complain", label = "表达不满", text = "" },
    { id = "apologize", label = "道歉", text = "" },
    { id = "leave", label = "告辞", text = "就此别过。" },
}

local function finite(v)
    return type(v) == "number" and v == v and v > -math.huge and v < math.huge
end

---@param value any
---@return number|nil
local function money(value)
    if finite(value) and value >= 0 then return value end
    return nil
end

---@param value number|nil
---@return string
local function valueText(value)
    if not finite(value) then return "资料异常" end
    return string.format("%.2f", value)
end

---@param before number|nil
---@param after number|nil
---@return string
local function changeText(before, after)
    if not finite(before) or not finite(after) then return "变化无法核实" end
    return string.format("%+.2f", after - before)
end

---@param id string
---@return table|nil
local function definition(id)
    for _, option in ipairs(DEFINITIONS) do
        if option.id == id then return option end
    end
    return nil
end

-- Family.opinion 内部的 state(gs) 会写 familyState；这里复用只读 kinship，
-- 按相同的 base + affection + care / [-100,100] 规则读现有关系，不创建关系行。
---@param gs table
---@param fromId number
---@param toId number
---@return number|nil
local function opinionOf(gs, fromId, toId)
    local _, base = Family.kinship(gs, fromId, toId)
    local relations = gs.familyState and gs.familyState.relations
    local relation = relations and relations[Family.key(fromId) .. ":" .. Family.key(toId)]
    if relation ~= nil and type(relation) ~= "table" then return nil end
    local affection = relation and relation.affection or 0
    local care = relation and relation.care or 0
    if not finite(base) or not finite(affection) or not finite(care) then return nil end
    local total = base + affection + care
    if not finite(total) then return nil end
    return math.max(-100, math.min(100, total))
end

---@param gs table
---@param person table
---@return string
local function roleOf(gs, person)
    local roles = Professions.roles(gs, person.id)
    return #roles > 0 and table.concat(roles, "、") or "身份资料未明"
end

---@param gs table
---@param person table
---@return string
local function locationOf(gs, person)
    local pid = person.personal and person.personal.provinceId
    local province = pid and gs.provinces and gs.provinces[pid]
    return province and (province.name or ("省" .. tostring(pid))) or "所在地资料未明"
end

---@param deps ConversationSessionDeps
---@return ConversationSession
function Session.new(deps)
    local self = setmetatable({}, Session)
    self:init(deps)
    return self
end

---@param deps ConversationSessionDeps
function Session:init(deps)
    assert(type(deps) == "table" and type(deps.world) == "function"
        and type(deps.current) == "function", "ConversationSession 需要 world/current 只读回调")
    self.deps = { world = deps.world, current = deps.current, onChanged = deps.onChanged }
    self.phase = "CLOSED"
    self.session = 0
    self.revision = 0
    self.pending = ""
    self.feedback = ""
    self.initial = { name = "", role = "" }
    self.playerGold = nil
    self.targetGold = nil
    self.opinion = nil
    self.ownOpinion = nil
    ---@type string[]
    self.history = {}
    ---@type ConversationBinding|nil
    self.binding = nil
    self.tokenOwner = {}
    self.displayStamp = ""
    self.location = ""
    self.month = 0
end

---@param phase string
function Session:transition(phase)
    self.phase = phase
    self.revision = self.revision + 1
end

---@return ConversationToken
function Session:token()
    return { owner = self.tokenOwner, session = self.session, revision = self.revision }
end

-- 必须先做版本/所属模型检查，再调用任何世界依赖。旧回调不能关闭/刷新新会话。
---@param token ConversationToken|nil
---@return boolean
function Session:matches(token)
    return type(token) == "table" and token.owner == self.tokenOwner
        and token.session == self.session and token.revision == self.revision
        and self.phase ~= "CLOSED"
end

---@return boolean, string
function Session:bindingValid()
    local binding = self.binding
    if not binding or self.phase == "CLOSED" then return false, "交流已关闭" end
    if not self.deps.current() then return false, "所属界面已失效" end
    local gs = self.deps.world()
    if gs ~= binding.world or not gs or gs.factions ~= binding.factions then
        return false, "当前世界已更换"
    end
    if gs.playerCharacterId ~= binding.actorId or Context.getBindingEpoch(gs) ~= binding.epoch then
        return false, "扮演身份已变更"
    end
    if Family.live(gs, binding.actorId) ~= binding.actor
        or Family.live(gs, binding.targetId) ~= binding.target then
        return false, "交流人物已失效或被替换"
    end
    local actor, target = binding.actor, binding.target
    if actor.id ~= binding.actorId or target.id ~= binding.targetId or actor.id == target.id then
        return false, "交流人物身份不符"
    end
    if not actor.factionId or actor.factionId ~= target.factionId then
        return false, "当前仅开放同国人物交流"
    end
    if not finite(actor.age) or not finite(target.age)
        or actor.age < Config.adultAge or target.age < Config.adultAge then
        return false, "双方须为成年人物"
    end
    if not actor.personal or not target.personal or not actor.personal.provinceId
        or actor.personal.provinceId ~= target.personal.provinceId then
        return false, "人物不在同一地点；旅行尚未开放"
    end
    if actor.training_ or target.training_ then
        return false, "人物外出历练中，无法当面互动"
    end
    return true, ""
end

---@param token ConversationToken|nil
---@return boolean, string
function Session:valid(token)
    if not self:matches(token) then return false, "旧会话或旧选项已失效" end
    return self:bindingValid()
end

---@param text string
function Session:record(text)
    self.history[#self.history + 1] = text
    while #self.history > Session.HISTORY_LIMIT do table.remove(self.history, 1) end
end

-- 只向模型复制显示值，不调用 ensure/register/opinion/locationNameOf 等会初始化世界的查询。
function Session:readDisplay()
    local binding = self.binding
    if not binding then return end
    local gs, actor, target = binding.world, binding.actor, binding.target
    self.initial.name = target.name or ("人物" .. tostring(binding.targetId))
    self.initial.role = roleOf(gs, target)
    self.location = locationOf(gs, target)
    self.playerGold = money(actor.personal and actor.personal.gold)
    self.targetGold = money(target.personal and target.personal.gold)
    self.opinion = opinionOf(gs, binding.targetId, binding.actorId)
    self.ownOpinion = opinionOf(gs, binding.actorId, binding.targetId)
    self.month = Family.month()
end

---@param id string
---@return boolean, string
function Session:actionAvailable(id)
    local binding = self.binding
    if not binding then return false, "交流已关闭" end
    local gs, actor, target = binding.world, binding.actor, binding.target
    if id == "complain" or id == "apologize" then
        return false, "尚未接入正式规则，暂不可用"
    end
    if id == "care" or id == "support" then
        if opinionOf(gs, binding.targetId, binding.actorId) == nil
            or opinionOf(gs, binding.actorId, binding.targetId) == nil then
            return false, "关系资料异常，未执行互动"
        end
    end
    if id == "care" then
        local relations = gs.familyState and gs.familyState.relations
        local relation = relations and relations[Family.key(binding.targetId) .. ":" .. Family.key(binding.actorId)]
        if relation and relation.lastCare == Family.month() then return false, "本月已关怀此人" end
    elseif id == "support" then
        local ownGold = money(actor.personal and actor.personal.gold)
        local theirGold = money(target.personal and target.personal.gold)
        if ownGold == nil or theirGold == nil or actor.personal == target.personal then
            return false, "个人钱包异常：双方余额须有限、非负且各自独立"
        end
        if ownGold < 1 then return false, "个人钱财不足；不能动用国库" end
        -- 极大浮点数会吞掉1金；既不能转出0金，也不能收款溢出/凭空销毁。
        -- 允许1e-9金浮点误差，不能用严格==1误拒工资/消费后的4.1等正常小数钱包。
        if not finite(theirGold + 1) or math.abs(ownGold - (ownGold - 1) - 1) > 1e-9
            or math.abs((theirGold + 1) - theirGold - 1) > 1e-9 then
            return false, "钱包数值过大，无法精确同额转账1金"
        end
    end
    return true, ""
end

---@param id string
---@return boolean, string
function Session:canChoose(id)
    if not definition(id) then return false, "未知选项" end
    local valid, reason = self:bindingValid()
    if not valid then return false, reason end
    if self.phase ~= "READY" then return false, "请先完成当前步骤" end
    return self:actionAvailable(id)
end

---@return ConversationOption[]
function Session:options()
    local out = {}
    for _, option in ipairs(DEFINITIONS) do
        local enabled, reason = self:canChoose(option.id)
        out[#out + 1] = { id = option.id, label = option.label, enabled = enabled,
            reason = reason, needsConfirm = option.id == "support" }
    end
    return out
end

---@return string
function Session:summary()
    if self.phase == "CLOSED" then return "人物交流已关闭。" end
    return string.format("%s · %s\n所在地：%s\n我的个人钱包 %s金 · 对方个人钱包 %s金\n对我好感 %s · 我对对方好感 %s",
        self.initial.name, self.initial.role, self.location, valueText(self.playerGold),
        valueText(self.targetGold), valueText(self.opinion), valueText(self.ownOpinion))
end

---@return string
function Session:confirmationText()
    local available, reason = self:actionAvailable("support")
    if not available then return "待确认的资助暂不可执行：" .. reason .. "。\n确认时将再次校验；也可取消。" end
    return string.format("确认从本人个人钱包资助1金？\n我：%s → %s金\n对方：%s → %s金\n同额转账，不动国库；同对象每月只计一次资助好感。\n取消不会改变余额或关系。",
        valueText(self.playerGold), valueText(self.playerGold and self.playerGold - 1),
        valueText(self.targetGold), valueText(self.targetGold and self.targetGold + 1))
end

-- 比较全部可见资料与选项；长度前缀避免名称/文本里的分隔符产生歧义。
---@return string
function Session:stamp()
    local parts = { self.phase, self.pending, self.feedback, self:summary(), tostring(self.month),
        tostring(self.playerGold), tostring(self.targetGold), tostring(self.opinion), tostring(self.ownOpinion),
        table.concat(self.history, "\n") }
    for _, option in ipairs(self:options()) do
        parts[#parts + 1] = option.id
        parts[#parts + 1] = tostring(option.enabled)
        parts[#parts + 1] = option.reason
    end
    local encoded = {}
    for _, part in ipairs(parts) do encoded[#encoded + 1] = tostring(#part) .. ":" .. part end
    return table.concat(encoded)
end

---@param targetId number
---@return boolean, string|nil
function Session:open(targetId)
    if self.phase == "APPLYING" then return false, "正在结算本次交流" end
    if not self.deps.current() then return false, "所属界面已失效" end
    local gs = self.deps.world()
    if not gs or type(gs.factions) ~= "table" then return false, "没有当前世界" end
    if not finite(targetId) or targetId <= 0 or targetId ~= math.floor(targetId) then
        return false, "目标人物ID无效"
    end
    local actorId = gs.playerCharacterId
    local actor, target = Family.live(gs, actorId), Family.live(gs, targetId)
    if not actor or not target then return false, "须选择当前世界存活人物" end
    local epoch = Context.getBindingEpoch(gs)
    local previous = self.binding
    if previous and self.phase ~= "CLOSED" and previous.world == gs
        and previous.factions == gs.factions and previous.actorId == actorId and previous.actor == actor
        and previous.targetId == targetId and previous.target == target and previous.epoch == epoch then
        local valid, reason = self:bindingValid()
        if not valid then return false, reason end
        return true, nil -- 幂等：不清记录、不换token、不刷新正在确认的内容。
    end
    -- 先检查候选，不让失败的open覆盖仍有效的现有会话。
    if actor.id == target.id then return false, "须选择另一位存活人物" end
    if not actor.factionId or actor.factionId ~= target.factionId then return false, "当前仅开放同国人物交流" end
    if not finite(actor.age) or not finite(target.age)
        or actor.age < Config.adultAge or target.age < Config.adultAge then return false, "双方须为成年人物" end
    if not actor.personal or not target.personal or not actor.personal.provinceId
        or actor.personal.provinceId ~= target.personal.provinceId then
        return false, "人物不在同一地点；旅行尚未开放"
    end
    if actor.training_ or target.training_ then return false, "人物外出历练中，无法当面互动" end
    self.binding = { world = gs, factions = gs.factions, actorId = actor.id, actor = actor,
        targetId = target.id, target = target, epoch = epoch }
    self.session = self.session + 1
    self.pending = ""
    self.feedback = "请选择交流选项。关怀与资助使用正式人物规则，问候与近况不改变数值。"
    self.history = { "与" .. (target.name or "该人物") .. "开始交谈。" }
    self:transition("READY")
    self:readDisplay()
    self.displayStamp = self:stamp()
    print(string.format("[ConversationSession] open session=%d actor=%s target=%s epoch=%s",
        self.session, tostring(actor.id), tostring(target.id), tostring(epoch)))
    return true, nil
end

function Session:close()
    if self.phase == "CLOSED" then return end
    self.pending = ""
    self.binding = nil
    self:transition("CLOSED")
    self.displayStamp = ""
    print(string.format("[ConversationSession] close session=%d", self.session))
end

---@return boolean changed 是否需要界面刷新/关闭；不通知onChanged，不执行任何事务
function Session:sync()
    if self.phase == "CLOSED" then return false end
    local valid, reason = self:bindingValid()
    if not valid then
        self:close()
        self.feedback = "交流结束：" .. reason
        return true
    end
    self:readDisplay()
    if self.phase == "CONFIRMING" then self.feedback = self:confirmationText() end
    local stamp = self:stamp()
    if stamp == self.displayStamp then return false end
    self.displayStamp = stamp
    self.revision = self.revision + 1
    return true
end

---@param reason string
---@return boolean, string
function Session:failed(reason)
    self.pending = ""
    self.feedback = reason
    self:readDisplay()
    self:transition("READY")
    self.displayStamp = self:stamp()
    return false, reason
end

-- 私有执行路径：只能由通过token与阶段校验的choose/confirm调用。
---@param id string
---@return boolean, string|nil
function Session:applyAction(id)
    local binding = self.binding
    if not binding then return false, "交流已关闭" end
    local valid, invalidReason = self:bindingValid()
    if not valid then return false, invalidReason end
    local available, reason = self:actionAvailable(id)
    if not available then return self:failed(reason) end
    self:readDisplay()
    local before = { playerGold = self.playerGold, targetGold = self.targetGold,
        opinion = self.opinion, ownOpinion = self.ownOpinion }
    local session = self.session
    self:transition("APPLYING") -- 调Actions/任何回调前即废弃旧token，防止连点/重入重复结算。
    local t = Time.getState()
    local callOK = false
    ---@type any pcall第二返回值可能为事务boolean，也可能为异常文本
    local succeeded = nil
    ---@type string|nil
    local result = nil
    if id == "care" then
        callOK, succeeded, result = pcall(Actions.care, binding.world, binding.actorId, binding.targetId, t)
    elseif id == "support" then
        callOK, succeeded, result = pcall(Actions.support, binding.world, binding.actorId, binding.targetId, 1, t)
    else
        return self:failed("未知正式事务")
    end
    -- 事务调用若触发外部重入，不把旧结果覆盖到关闭/新开的会话。
    local stillBound = self.binding == binding and self.session == session and self.phase == "APPLYING"
    if stillBound then
        local stillValid = self:bindingValid()
        if not stillValid then self:sync(); stillBound = false end
    end
    if not callOK or succeeded ~= true then
        local failure = callOK and tostring(result or "事务未完成")
            or ("事务异常：" .. tostring(succeeded) .. "。未自动重试，请核对当前余额与人物记录。")
        print("[ConversationSession] " .. failure)
        if stillBound then return self:failed(failure) end
        return false, failure
    end
    if stillBound then
        self:readDisplay()
        self.pending = ""
        local option = definition(id)
        self:record("我：" .. (option and option.text or id))
        self:record(self.initial.name .. "：" .. (id == "care" and "多谢关怀。" or "多谢相助。"))
        self.feedback = string.format("%s\n我的个人钱包：%s → %s金（%s）\n对方个人钱包：%s → %s金（%s）\n对我好感：%s → %s（%s）\n我对对方好感：%s → %s（%s）",
            tostring(result or "互动完成"), valueText(before.playerGold), valueText(self.playerGold),
            changeText(before.playerGold, self.playerGold), valueText(before.targetGold), valueText(self.targetGold),
            changeText(before.targetGold, self.targetGold), valueText(before.opinion), valueText(self.opinion),
            changeText(before.opinion, self.opinion), valueText(before.ownOpinion), valueText(self.ownOpinion),
            changeText(before.ownOpinion, self.ownOpinion))
        self:record(self.feedback)
        self:transition("RESULT")
        self.displayStamp = self:stamp()
    end
    -- 只通知成功事务。通知在模型收尾之后；通知可关闭/切换UI，之后不再写模型。
    if self.deps.onChanged then
        local notified, err = pcall(self.deps.onChanged)
        if not notified then print("[ConversationSession] onChanged异常：" .. tostring(err)) end
    end
    return true, nil
end

---@param id string
---@param token ConversationToken|nil
---@return boolean, string|nil
function Session:choose(id, token)
    local valid, invalidReason = self:valid(token)
    if not valid then return false, invalidReason end
    local enabled, reason = self:canChoose(id)
    if not enabled then return false, reason end
    if id == "leave" then self:close(); return true, nil end
    if id == "care" then return self:applyAction(id) end
    self:readDisplay()
    if id == "support" then
        self.pending = id
        self.feedback = self:confirmationText()
        self:transition("CONFIRMING")
    else
        local option = definition(id)
        self:record("我：" .. (option and option.text or id))
        if id == "greet" then
            self:record(self.initial.name .. "：有礼了。")
            self.feedback = "问候完成，未改变个人钱财或人物关系。"
        elseif id == "news" then
            self:record(self.initial.name .. "：现于" .. self.location .. "，身份为" .. self.initial.role .. "。")
            self.feedback = "以上为当前人物的真实所在地与职业资料；没有生成任务、传闻或世界事件。"
        end
        self:transition("RESULT")
    end
    self.displayStamp = self:stamp()
    return true, nil
end

---@param token ConversationToken|nil
---@return boolean, string|nil
function Session:confirm(token)
    local valid, reason = self:valid(token)
    if not valid then return false, reason end
    if self.phase ~= "CONFIRMING" or self.pending ~= "support" then return false, "当前阶段不允许确认" end
    -- 不能信任按钮禁用状态或显示预览；applyAction重读实际双方钱包和身份后才提交。
    return self:applyAction("support")
end

---@param token ConversationToken|nil
---@return boolean, string|nil
function Session:cancel(token)
    local valid, reason = self:valid(token)
    if not valid then return false, reason end
    if self.phase ~= "CONFIRMING" then return false, "当前没有待取消的确认" end
    self.pending = ""
    self.feedback = "已取消本次资助，未提交转账或好感事务。"
    self:readDisplay()
    self:transition("READY")
    self.displayStamp = self:stamp()
    return true, nil
end

---@param token ConversationToken|nil
---@return boolean, string|nil
function Session:continue(token)
    local valid, reason = self:valid(token)
    if not valid then return false, reason end
    if self.phase ~= "RESULT" then return false, "请先完成当前步骤" end
    self.feedback = "请选择下一项交流；置灰选项附有不可用原因。"
    self:readDisplay()
    self:transition("READY")
    self.displayStamp = self:stamp()
    return true, nil
end

return Session
