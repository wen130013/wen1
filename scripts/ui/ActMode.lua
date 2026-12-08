-- ============================================================================
-- ActMode.lua — 国交行动模式（2026-10-10 从 main.lua 拆出，124 行）
--
-- 用户原话："点别国要能暗杀/间谍…不只是宣战"、"外交面板点一个行动 → 回地图点/涂抹国家直接执行"。
--
-- 拆分模式：状态（actMode_ / actPaintedFactions_）随块搬进本模块；
--   install() 把 6 个函数挂回**同名全局**，所以 main.lua 的调用点无需改动。
--   mapWidget_ 是 main.lua 的模块级状态 → 用 setDeps 注入取值函数。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

-- ============================================================================

-- ============================================================================
-- 国交行动（2026-09-16 · 用户："点别国要能暗杀/间谍…不只是宣战"，
--   且"外交面板点一个行动 → 回地图点/涂抹国家直接执行"）
-- ============================================================================

--- 本次涂抹已经处理过的国家（避免涂一下刷十条宣战；松开时清空）
local actPaintedFactions_ = {}

--- 当前国交行动模式（nil = 不在模式里）
local actMode_ = nil   --[[@as table|nil]]

--- 是否正处于国交行动（点地图执行宣战/改善关系…）
---@return boolean
function M.IsActMode()
    return actMode_ ~= nil
end

--- 该省能不能作为"国交行动"的目标（涂抹起点判定 + 点击过滤都用它）
---@param provinceId number|nil
---@return boolean
function M.IsActModeTarget(provinceId)
    if not provinceId or not actMode_ then return false end
    local prov = deps.GameState.getProvince(provinceId)
    if not prov or prov.isWasteland then return false end
    -- 只能对"别人家的省"动手（自己的省/无主地跳过）
    return prov.ownerId ~= nil and prov.ownerId ~= deps.GameState.playerFactionId
end

--- 执行一条国交行动（按 id 分发；没实现的给明确提示）
---@param actionId string
---@param targetFactionId number
---@return boolean handled
function M.RunInteraction(actionId, targetFactionId)
    local Interactions = require("data.Interactions")
    local act = Interactions.get(actionId)
    local target = deps.GameState.getFaction(targetFactionId)
    local tname = target and target.name or "?"
    if not act then return false end

    if not act.impl then
        -- 用户："先把内容做出来，能不能用先不管" → 摆出来，点了明确说没开放
        print(string.format("[国交] %s → %s（尚未开放）", act.name, tname))
        deps.GameState.addMessage("「" .. act.name .. "」尚未开放：" .. act.desc, "info")
        return true
    end

    local pid = deps.GameState.playerFactionId
    if not require("core.PlayerContext").requireAction(deps.GameState, "外交", pid) then return false end
    if actionId == "war" then
        local ok, reason = deps.DiplomacySystem.declareWar(deps.GameState, pid, targetFactionId)
        print(string.format("[国交] 宣战 → %s ok=%s %s", tname, tostring(ok), tostring(reason or "")))
        if ok then
            deps.GameState.addMessage("向 " .. tname .. " 宣战！", "war")
            deps.GameUI.forceRefreshWarList(deps.GameState)
        else
            deps.GameState.addMessage("无法宣战：" .. tostring(reason), "warning")
        end
    elseif actionId == "improve" then
        local ok, reason = deps.DiplomacySystem.improveRelation(deps.GameState, pid, targetFactionId)
        print(string.format("[国交] 改善关系 → %s ok=%s %s", tname, tostring(ok), tostring(reason or "")))
        if ok then
            deps.GameState.addMessage("已遣使改善与 " .. tname .. " 的关系", "diplomacy")
        else
            deps.GameState.addMessage("改善关系失败：" .. tostring(reason), "warning")
        end
    elseif actionId == "peace" then
        local ok, terms = deps.DiplomacySystem.preparePeaceOffer(deps.GameState, pid, targetFactionId)
        print(string.format("[国交] 求和 → %s ok=%s", tname, tostring(ok)))
        if not ok then
            deps.GameState.addMessage("无法求和：" .. tostring(terms), "warning")
            return true
        end
        local chance = deps.WarSystem.getPeaceAcceptChance(deps.GameState, pid, targetFactionId)
        deps.GameUI.showPeaceDialog(deps.GameState, {
            mode = "propose", proposerId = pid, targetId = targetFactionId,
            terms = terms, chance = chance,
        })
    elseif actionId == "gift" or actionId == "assassinate"
        or actionId == "spy" or actionId == "instigate" then
        -- ── 四行动（2026-10-22）──
        --   实现在 systems/CovertActions.lua；这里只做结果提示。
        local Covert = require("systems.CovertActions")
        local ok, reason = Covert.run(actionId, deps.GameState, targetFactionId, tname)
        if not ok then
            deps.GameState.addMessage(tostring(reason), "warning")
        end
        print(string.format("[国交] %s → %s ok=%s %s",
            act.name, tname, tostring(ok), tostring(reason or "")))
    end
    return true
end

--- 地图上涂/点到某个省 → 对该省所属国家执行当前行动
---@param provinceId number
---@param isDrag boolean 是否来自"涂抹"（涂抹时每个国家只触发一次）
function M.RunInteractionOnProvince(provinceId, isDrag)
    if not actMode_ then return end
    local prov = deps.GameState.getProvince(provinceId)
    if not prov or not prov.ownerId then return end
    if prov.ownerId == deps.GameState.playerFactionId then return end
    if isDrag then
        if actPaintedFactions_[prov.ownerId] then return end
        actPaintedFactions_[prov.ownerId] = true
    end
    M.RunInteraction(actMode_.id, prov.ownerId)
end

--- 进入国交行动模式（外交面板点了某个行动 → 关面板 → 回地图点/涂抹）
---@param actionId string
function M.EnterActMode(actionId)
    local Interactions = require("data.Interactions")
    local act = Interactions.get(actionId)
    if not act then return end
    actMode_ = act
    local actPaintedFactions_ = {}
    deps.GameUI.hideDiplomacy()
    deps.GameUI.showActBanner(act.name, act.desc, act.paintable)
    if deps.getMapWidget() then
        deps.getMapWidget().paintEnabled = act.paintable   -- 可涂抹的行动才接管拖动（否则保持拖地图）
    end
    print("[Main] 进入国交行动模式：" .. act.id)
end

--- 退出国交行动模式
function M.ExitActMode()
    if not actMode_ then return end
    print("[Main] 退出国交行动模式：" .. actMode_.id)
    actMode_ = nil
    local actPaintedFactions_ = {}
    deps.GameUI.hideActBanner()
    if deps.getMapWidget() then
        deps.getMapWidget().paintEnabled = deps.GameUI.isPeacePickMode()
    end
end


--- 是否处于国交行动模式（外部读状态用，避免直接碰内部 actMode_）
---@return boolean
function M.isActive()
    return actMode_ ~= nil
end

--- 清空"本次涂抹已处理过的国家"（松开鼠标时由 main.lua 的 onPaintEnd 调）
function M.clearPainted()
    actPaintedFactions_ = {}
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, DiplomacySystem, WarSystem, getMapWidget }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

--- 把 6 个函数挂回全局（main.lua 现有调用点直接按原名调用，无需改动）
function M.install()
    _G.IsActMode                  = M.IsActMode
    _G.IsActModeTarget            = M.IsActModeTarget
    _G.RunInteraction             = M.RunInteraction
    _G.RunInteractionOnProvince   = M.RunInteractionOnProvince
    _G.EnterActMode               = M.EnterActMode
    _G.ExitActMode                = M.ExitActMode
end

return M
