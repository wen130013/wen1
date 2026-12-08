-- ============================================================================
-- Sandbox.lua — 沙盒模式核心逻辑（2026-10-24）
--
-- 用户口径（照 Age of History 3 的沙盒）：局内上帝模式，能
--   ① 加资源  ② 改省份归属  ③ 强制开战/停战  ④ 改关系/结盟
--
-- 分两层：
--   * 本文件 = **纯数据操作**，不碰 UI（照 ModPack/ModManager 的分工）
--   * ui/panels/SandboxPanel.lua = 界面，只调这里的函数
--
-- ⚠️ 只允许在沙盒模式（GameState.sandboxMode == true）下生效；
--   所有函数入口都自己再校验一次，避免误调。
-- ============================================================================

local M = {}

-- ---------------------------------------------------------------------------
-- 开关
-- ---------------------------------------------------------------------------

--- 当前局是否处于沙盒模式
---@param gameState table
---@return boolean
function M.isEnabled(gameState)
    return gameState ~= nil and gameState.sandboxMode == true
end

-- ---------------------------------------------------------------------------
-- ① 加资源
-- ---------------------------------------------------------------------------

--- 给某国加金/粮，可正可负（负数会夹到 0）
---@param gameState table
---@param factionId number
---@param gold number
---@param food number
---@return boolean ok
function M.addResources(gameState, factionId, gold, food)
    if not M.isEnabled(gameState) then return false end
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return false end
    f.gold = math.max(0, (f.gold or 0) + (gold or 0))
    f.food = math.max(0, (f.food or 0) + (food or 0))
    print(string.format("[Sandbox] %s 资源 → 金%.0f 粮%.0f（现 %.0f/%.0f）",
        f.name or tostring(factionId), gold or 0, food or 0, f.gold, f.food))
    return true
end

--- 给某国的所有省加驻军（受省补给上限影响的下限保护不做，沙盒就是要能超）
---@param gameState table
---@param factionId number
---@param amount number 每省加多少
---@return number total 实际加了多少人
function M.addGarrison(gameState, factionId, amount)
    if not M.isEnabled(gameState) then return 0 end
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return 0 end
    local total = 0
    for _, pid in ipairs(f.provinces or {}) do
        local p = gameState.provinces[pid]
        if p and not p.isWasteland then
            p.garrison = math.max(0, (p.garrison or 0) + amount)
            total = total + amount
        end
    end
    f.armySize = math.max(0, (f.armySize or 0) + total)
    print(string.format("[Sandbox] %s 驻军 +%d（共 %d）", f.name or tostring(factionId), amount, total))
    return total
end

-- ---------------------------------------------------------------------------
-- ② 改省份归属
-- ---------------------------------------------------------------------------

--- 把某省划给某国（factionId 传 nil = 改成无主）
---   同时清掉占领状态与本地战斗，避免留下"归了别人但还在交战"的脏数据。
---@param gameState table
---@param provinceId number
---@param factionId number|nil
---@return boolean ok
---@return string|nil reason
function M.setProvinceOwner(gameState, provinceId, factionId)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local p = gameState.provinces and gameState.provinces[provinceId]
    if not p then return false, "省份不存在" end
    if p.isWasteland and factionId then return false, "荒地不能划给国家" end
    if factionId and not (gameState.factions and gameState.factions[factionId]) then
        return false, "目标国家不存在"
    end

    local old = p.ownerId
    -- 从旧主人的省列表摘掉（防止一个省挂在两国名下）
    local oldF = old and gameState.factions[old]
    if oldF and oldF.provinces then
        for i = #oldF.provinces, 1, -1 do
            if oldF.provinces[i] == provinceId then table.remove(oldF.provinces, i) end
        end
    end

    p.ownerId = factionId
    p.occupiedBy = nil                       -- 换主人时清占领状态，否则实控方还是旧国
    if gameState.battles then gameState.battles[provinceId] = nil end

    -- 加入新主人的省列表（去重）
    if factionId then
        local newF = gameState.factions[factionId]
        newF.provinces = newF.provinces or {}
        local exists = false
        for _, pid in ipairs(newF.provinces) do
            if pid == provinceId then exists = true break end
        end
        if not exists then newF.provinces[#newF.provinces + 1] = provinceId end
    end

    print(string.format("[Sandbox] 省 %d 归属：%s → %s", provinceId,
        tostring(old), tostring(factionId)))
    return true
end

-- ---------------------------------------------------------------------------
-- ③ 强制开战 / 停战
-- ---------------------------------------------------------------------------

--- 强制两国开战：跳过 canDeclareWar 的所有检查（冷却、附庸、已交战等）
---@param gameState table
---@param attackerId number
---@param defenderId number
---@return boolean ok
---@return string|nil reason
function M.forceWar(gameState, attackerId, defenderId)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    if attackerId == defenderId then return false, "不能对自己宣战" end
    local a = gameState.factions and gameState.factions[attackerId]
    local d = gameState.factions and gameState.factions[defenderId]
    if not a or a.alive == false then return false, "攻击方不存在或已灭亡" end
    if not d or d.alive == false then return false, "防守方不存在或已灭亡" end

    -- 关系表按 min/max 两段键存（见 DiplomacySystem.getRelation）。
    local lo, hi = math.min(attackerId, defenderId), math.max(attackerId, defenderId)
    local row = gameState.relations and gameState.relations[lo]
    local rel = row and row[hi]
    if rel and rel.atWar then return false, "两国已在交战" end

    -- 绕开 DiplomacySystem.declareWar 的 canDeclareWar，直接建战争
    local WarSystem = require("systems.WarSystem")
    if rel then rel.atWar = true end
    WarSystem.startWar(gameState, attackerId, defenderId)
    print(string.format("[Sandbox] 强制开战：%s → %s", tostring(attackerId), tostring(defenderId)))
    return true
end

--- 强制两国停战：清战争状态与战争记录
---@param gameState table
---@param f1 number
---@param f2 number
---@return boolean ok
---@return string|nil reason
function M.forcePeace(gameState, f1, f2)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    -- 关系表按 min/max 两段键存（见 DiplomacySystem.getRelation），不是 [f1][f2]。
    local lo, hi = math.min(f1, f2), math.max(f1, f2)
    local row = gameState.relations and gameState.relations[lo]
    local rel = row and row[hi]
    if not rel or not rel.atWar then return false, "两国不在交战" end

    rel.atWar = false

    -- gs.wars 是**字符串键的表**，键为 "min_max"（见 WarSystem 的 local warKey）。
    -- warKey 是 local 不可外部调用，这里按同一格式构造。
    if gameState.wars then
        local key = math.min(f1, f2) .. "_" .. math.max(f1, f2)
        gameState.wars[key] = nil
    end
    print(string.format("[Sandbox] 强制停战：%s ↔ %s", tostring(f1), tostring(f2)))
    return true
end

-- ---------------------------------------------------------------------------
-- ④ 改关系 / 结盟
-- ---------------------------------------------------------------------------

--- 直接设定两国关系值（-200..200）
---@param gameState table
---@param f1 number
---@param f2 number
---@param value number
---@return boolean ok
function M.setRelation(gameState, f1, f2, value)
    if not M.isEnabled(gameState) then return false end
    -- 关系表按 min/max 两段键存（DiplomacySystem.getRelation 同款）
    local lo, hi = math.min(f1, f2), math.max(f1, f2)
    local row = gameState.relations and gameState.relations[lo]
    local rel = row and row[hi]
    if not rel then return false end
    local v = math.max(-200, math.min(200, value or 0))
    rel.value = v
    print(string.format("[Sandbox] 关系 %s↔%s = %d", tostring(f1), tostring(f2), v))
    return true
end

--- 建立或解除同盟。走 DiplomacySystem 的真实接口，保持日志与关系值行为一致。
---   强制结盟要绕过 canFormAlliance 的部分检查（比如关系太低），所以失败时直接写 rel.ally。
---@param gameState table
---@param f1 number
---@param f2 number
---@param allied boolean
---@return boolean ok
function M.setAlliance(gameState, f1, f2, allied)
    if not M.isEnabled(gameState) then return false end
    if f1 == f2 then return false end
    local D = require("systems.DiplomacySystem")
    if allied then
        local ok = D.formAlliance(gameState, f1, f2)
        if ok then return true end
        -- 正常路径被拒（如"交战中不能结盟"）→ 沙盒直接写，不承诺一致性
        local lo, hi = math.min(f1, f2), math.max(f1, f2)
        local row = gameState.relations and gameState.relations[lo]
        local rel = row and row[hi]
        if not rel then return false end
        rel.ally = true
        print(string.format("[Sandbox] 强制同盟 %s↔%s（绕过校验）", tostring(f1), tostring(f2)))
        return true
    else
        local ok = D.breakAlliance(gameState, f1, f2)
        if ok then return true end
        local lo, hi = math.min(f1, f2), math.max(f1, f2)
        local row = gameState.relations and gameState.relations[lo]
        local rel = row and row[hi]
        if not rel then return false end
        rel.ally = false
        print(string.format("[Sandbox] 强制解盟 %s↔%s", tostring(f1), tostring(f2)))
        return true
    end
end

-- ---------------------------------------------------------------------------
-- ⑤ 召唤任意兵种（无视兵源/钱粮/人口/国籍限制）
-- ---------------------------------------------------------------------------

--- 在某国某省直接添加指定兵种的兵，不扣钱粮人口、不看解锁、不看交战。
---   兵仍属于该国的该省（战斗/占领/胜负全依赖 factionId，不做无国籍军队）。
---@param gameState table
---@param factionId number
---@param provinceId number
---@param unitId string
---@param count number
---@return boolean ok
---@return string|nil reason
function M.summonTroops(gameState, factionId, provinceId, unitId, count)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local f = gameState.factions and gameState.factions[factionId]
    local p = gameState.provinces and gameState.provinces[provinceId]
    local Units = require("data.Units")
    if not f then return false, "国家不存在" end
    if not p then return false, "省份不存在" end
    if not Units.get(unitId) then return false, "未知兵种" end
    local n = math.floor(count or 0)
    if n <= 0 then return false, "数量必须大于零" end

    -- 先加 garrison，再让 Units.addTroops 按"已有兵 + 新兵"重算比例
    --（addTroops 期望调用方已经把总数加进去，见其内部注释）
    p.garrison = (p.garrison or 0) + n
    Units.addTroops(p, f, unitId, n)
    f.armySize = (f.armySize or 0) + n
    print(string.format("[Sandbox] 召唤 %s ×%d → %s 省%d（不扣钱粮）",
        unitId, n, tostring(f.name), provinceId))
    return true
end

-- ---------------------------------------------------------------------------
-- ⑥ 切换掌控国家 / 变成游侠
-- ---------------------------------------------------------------------------

--- 返回可选的国家列表（只列活着的）
---@param gameState table
---@return table[] list { id, name, provinces }
function M.listFactions(gameState)
    local out = {}
    for _, f in pairs(gameState.factions or {}) do
        if f.alive ~= false and f.id ~= nil then
            out[#out + 1] = {
                id = f.id, name = f.name or ("国家" .. tostring(f.id)),
                provinces = #(f.provinces or {}),
            }
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

-- ---------------------------------------------------------------------------
-- ⑦ 科技：强制解锁 / 取消
-- ---------------------------------------------------------------------------

--- 设定某条科技的完成状态（true=已完成，false=取消）
---@param gameState table
---@param factionId number
---@param techId string
---@param done boolean
---@return boolean ok
function M.setTech(gameState, factionId, techId, done)
    if not M.isEnabled(gameState) then return false end
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return false end
    f.techs = f.techs or {}
    if done then
        f.techs[techId] = true
    else
        f.techs[techId] = nil
    end
    print(string.format("[Sandbox] %s 科技 %s → %s",
        tostring(f.name), techId, done and "完成" or "取消"))
    return true
end

--- 一键解锁某国的全部科技
---@param gameState table
---@param factionId number
---@return number count 解锁了多少条
function M.unlockAllTechs(gameState, factionId)
    if not M.isEnabled(gameState) then return 0 end
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return 0 end
    local Techs = require("data.Techs")
    f.techs = f.techs or {}
    local count = 0
    for _, def in ipairs(Techs.all()) do
        if not f.techs[def.id] then
            f.techs[def.id] = true
            count = count + 1
        end
    end
    print(string.format("[Sandbox] %s 解锁全部科技 %d 条", tostring(f.name), count))
    return count
end

--- 清空某国的全部科技
---@param gameState table
---@param factionId number
---@return number count
function M.clearAllTechs(gameState, factionId)
    if not M.isEnabled(gameState) then return 0 end
    local f = gameState.factions and gameState.factions[factionId]
    if not f or not f.techs then return 0 end
    local count = 0
    for id in pairs(f.techs) do
        f.techs[id] = nil
        count = count + 1
    end
    print(string.format("[Sandbox] %s 清空科技 %d 条", tostring(f.name), count))
    return count
end

-- ---------------------------------------------------------------------------
-- ⑧ 政策：设定某国某条政策轴的选择
-- ---------------------------------------------------------------------------

--- 设定某国某政策轴选第几档
---   存储口径照 PolicySystem.getAxisIndex：faction.policyAxes[axisId] = **1 基**索引。
---   index 传 0 基档位（面板按数组下标来），内部转成 1 基。
---@param gameState table
---@param factionId number
---@param axisId string
---@param index number 0 基档位
---@return boolean ok
---@return string|nil reason
function M.setPolicy(gameState, factionId, axisId, index)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local f = gameState.factions and gameState.factions[factionId]
    if not f then return false, "国家不存在" end
    local Policy = require("systems.PolicySystem")
    local axis = Policy.findAxis and Policy.findAxis(axisId)
    if not axis then return false, "政策轴不存在" end
    local options = axis.options or {}
    if #options == 0 then return false, "该政策轴没有选项" end
    local zeroBased = math.max(0, math.min(#options - 1, math.floor(index or 0)))
    f.policyAxes = f.policyAxes or {}
    f.policyAxes[axisId] = zeroBased + 1        -- 存 1 基
    print(string.format("[Sandbox] %s 政策 %s → 第%d档（%s）",
        tostring(f.name), axisId, zeroBased + 1,
        tostring(options[zeroBased + 1] and (options[zeroBased + 1].name or options[zeroBased + 1]) or "?")))
    return true
end

--- 返回全部政策轴（供面板列按钮）
---@return table[]
function M.listPolicyAxes()
    local Policy = require("systems.PolicySystem")
    return Policy.AXES or {}
end

-- ---------------------------------------------------------------------------
-- ⑨ 召唤兵种（带选择：由面板先选目标国/省/兵种，再调这里）
-- ---------------------------------------------------------------------------

--- 返回全部兵种定义（供面板列按钮）
---@return table[]
function M.listUnits()
    local Units = require("data.Units")
    local out = {}
    for _, def in ipairs(Units.defs) do
        out[#out + 1] = { id = def.id, name = def.name, cat = def.cat, size = def.size }
    end
    return out
end

-- ---------------------------------------------------------------------------
-- ⑩ 按省读兵种编成（照 AoH3 的"军队"面板：能看到该省现在有什么兵、各多少）
-- ---------------------------------------------------------------------------

--- 某省当前的兵种明细（兵种 id -> 人数）
---@param gameState table
---@param provinceId number
---@return table<string, number> detail
function M.provinceDetail(gameState, provinceId)
    local p = gameState.provinces and gameState.provinces[provinceId]
    local out = {}
    if not p then return out end
    local garrison = p.garrison or 0
    if garrison <= 0 then return out end
    local Units = require("data.Units")
    local f = p.ownerId and gameState.factions[p.ownerId] or nil
    local mix = Units.mixOf(p, f)
    for id, ratio in pairs(mix) do
        local n = math.floor(garrison * ratio + 0.5)
        if n > 0 then out[id] = n end
    end
    return out
end

--- 从某省移除指定兵种若干人（沙盒专用：不退款、不计士气）
---@param gameState table
---@param factionId number
---@param provinceId number
---@param unitId string
---@param count number
---@return boolean ok
---@return string|nil reason
function M.removeTroops(gameState, factionId, provinceId, unitId, count)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local f = gameState.factions and gameState.factions[factionId]
    local p = gameState.provinces and gameState.provinces[provinceId]
    if not f or not p then return false, "国家或省份不存在" end
    local detail = M.provinceDetail(gameState, provinceId)
    local have = detail[unitId] or 0
    local n = math.floor(count or 0)
    if n <= 0 then return false, "数量必须大于零" end
    n = math.min(n, have)
    if n <= 0 then return false, "该省没有这个兵种" end

    local total = p.garrison or 0
    p.garrison = math.max(0, total - n)
    -- 按剩余构成重算比例（直接覆盖 unitMix，避免累计误差）
    local Units = require("data.Units")
    local remain = {}
    local sum = 0
    for id, cnt in pairs(detail) do
        local left = (id == unitId) and (cnt - n) or cnt
        if left > 0 then remain[id] = left; sum = sum + left end
    end
    if sum > 0 then
        local mix = {}
        for id, cnt in pairs(remain) do mix[id] = cnt / sum end
        p.unitMix = mix
    else
        p.unitMix = nil
    end
    f.armySize = math.max(0, (f.armySize or 0) - n)
    print(string.format("[Sandbox] 移除 %s ×%d ← %s 省%d",
        unitId, n, tostring(f.name), provinceId))
    return true
end

-- ---------------------------------------------------------------------------
-- ⑪ 建筑：瞬间建成 / 拆除（照 AoH3 的「建筑」入口）
-- ---------------------------------------------------------------------------

--- 返回全部建筑定义（供面板列按钮）
---@return table[]
function M.listBuildings()
    local Catalog = require("data.Buildings")
    return Catalog.list or {}
end

--- 某省已建成的建筑（id -> { level, condition, active }）
---@param gameState table
---@param provinceId number
---@return table<string, table>
function M.provinceBuildings(gameState, provinceId)
    local B = require("systems.BuildingSystem")
    local state = B.get(gameState, provinceId)
    return state.buildings or {}
end

--- 瞬间建成某建筑：跳过费用、工期、施工位，直接写入完工态。
---   与正常建设的区别：不扣公库、不改账本、不排施工队列。
---@param gameState table
---@param provinceId number
---@param defId string
---@return boolean ok
---@return string|nil reason
function M.buildInstant(gameState, provinceId, defId)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local p = gameState.provinces and gameState.provinces[provinceId]
    if not p then return false, "省份不存在" end
    local Catalog = require("data.Buildings")
    local def = Catalog.get and Catalog.get(defId)
    if not def then return false, "建筑类型不存在" end
    local B = require("systems.BuildingSystem")
    local state = B.get(gameState, provinceId)
    if state.buildings[defId] then return false, "本省已有此建筑" end
    state.buildings[defId] = { level = 1, condition = 100, active = true }
    print(string.format("[Sandbox] 省%d 瞬间建成 %s（不扣费）", provinceId, def.name))
    return true
end

--- 拆除某建筑（直接从数据里删，不退款）
---@param gameState table
---@param provinceId number
---@param defId string
---@return boolean ok
---@return string|nil reason
function M.removeBuilding(gameState, provinceId, defId)
    if not M.isEnabled(gameState) then return false, "未开启沙盒模式" end
    local B = require("systems.BuildingSystem")
    local state = B.get(gameState, provinceId)
    if not state.buildings[defId] then return false, "本省没有此建筑" end
    state.buildings[defId] = nil
    print(string.format("[Sandbox] 省%d 拆除 %s", provinceId, defId))
    return true
end

return M
