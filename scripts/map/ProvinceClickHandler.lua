-- ============================================================================
-- ProvinceClickHandler.lua — 地图点省分发（2026-10-10 从 main.lua 拆出，66 行）
--
-- 按当前模式分发：空白点击 / 征召选地区 / 国交行动 / 和平会议选省 / 废土 /
--   盟友视角 / 默认（选中省 + 开省份面板）。**每帧高频路径**。
--
-- 拆分模式：导出 M.onProvinceClicked(provinceId)；依赖通过 setDeps 注入。
-- ============================================================================

local M = {}

---@type table<string, any>
local deps = {}

function M.onProvinceClicked(provinceId)
    if not provinceId then
        deps.GameUI.hideProvincePanel()
        deps.GameUI.hideUnitPanel()      -- 点空白：军队面板一起收（2026-09-23）
        -- 点空白 = 彻底取消选中：地图上的省份高亮 / 军队金光一起熄灭（2026-09-23）
        if deps.getMapWidget() and deps.getMapWidget().clearSelectionHighlight then
            deps.getMapWidget():clearSelectionHighlight()
        end
        return
    end

    -- 沙盒选省模式（2026-10-24）：点地图选省 → 回填沙盒面板，不触发别的面板
    if deps.GameUI.isSandboxPickMode and deps.GameUI.isSandboxPickMode() then
        deps.GameUI.onSandboxProvincePicked(provinceId)
        return
    end

    -- 征召军队的"选地区"模式（2026-09-19）：点地图选省 → 回填弹窗，不触发别的面板
    if deps.GameUI.isArmyPickMode and deps.GameUI.isArmyPickMode() then
        deps.GameUI.setArmyProvince(provinceId)
        return
    end

    local prov = deps.GameState.getProvince(provinceId)
    if not prov then return end

    -- 国交行动模式：点地图上的国家 = 对该国执行这个行动（宣战/改善关系…）
    if deps.ActMode.isActive() then
        if deps.IsActModeTarget(provinceId) then
            deps.RunInteractionOnProvince(provinceId, false)
        else
            deps.GameState.addMessage("请点击别国的领土", "info")
        end
        return
    end

    -- 和平会议选省模式：点击地图敌省 = 加入/移出割让清单（HOI4 式）
    if deps.GameUI.isPeacePickMode() then
        deps.GameUI.togglePeaceProvincePick(provinceId)
        return
    end

    -- 沙漠废土不可点击（2026-09-01）：不显示面板
    if prov.isWasteland then
        deps.GameUI.hideProvincePanel()
        deps.GameUI.hideUnitPanel()
        return
    end

    -- 盟友模式：点击某个国家 → 以其为视角着色（2026-09-01）
    if deps.GameState.mapMode == "ally" and prov.ownerId then
        deps.GameState.allyViewFactionId = prov.ownerId
    end

    -- Update map selection
    if deps.getMapWidget() and deps.getMapWidget().setSelectedProvince then
        deps.getMapWidget():setSelectedProvince(provinceId)
    end

    -- Show province info panel
    deps.GameUI.showProvincePanel(provinceId, prov)

    -- 军队面板**只从旗子进**（2026-09-23 用户："我点一个区块会自动相当于点那个军队，这是错误"）：
    --   点省份本身不再自动弹军队面板；顺手把之前开着的收起、军队金光清掉
    --   （军队面板入口 = 点地图上的旗子；行军面板里点"停止"也会转成驻军形态继续显示）
    deps.GameUI.hideUnitPanel()
    if deps.getMapWidget() and deps.getMapWidget().clearArmyHighlight then
        deps.getMapWidget():clearArmyHighlight()
    end

    print("[Main] 选中省份: " .. prov.name .. " (ID:" .. provinceId .. ")")
end

--- 注入 main.lua 的模块级依赖
---@param t table { GameState, GameUI, ActMode, getMapWidget, IsActModeTarget, RunInteractionOnProvince }
function M.setDeps(t)
    for k, v in pairs(t) do deps[k] = v end
end

return M
