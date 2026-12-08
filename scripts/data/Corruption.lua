-- ============================================================================
-- Corruption.lua — 贪腐性格驱动表（2026-10-19，地方官考课制 · 批 2）
--
-- 用户口径（2026-10-19）：
--   "贪腐由【性格特质】驱动（贪婪/勤勉/公正/狡诈…），不是忠诚度"
--   "性格只调【数量与风险】，不锁死行为，不进任何评分项"
--
-- 两条路：
--   siphon  —— 私吞系数：决定【贪多少】（对民心【无影响】）
--   expose  —— 暴露修正：决定【多容易被查】（批 3 考课时用）
--
-- ⚠️ 本表**按人读**，不复用 Traits.sumMods（那个按【势力】聚合，
--   给的是全国加成，读不出"某个县令贪多少"）。
--
-- 数值口径（照 CK3 TGP 的 merit/governor 系数量级，但**数值自定**：
--   Paradox EULA 只允许参考机制，不可复制数据）：
--   基础私吞率 0.20；性格系数围绕 1.0 上下浮动。
-- ============================================================================

local Corruption = {}

--- 贪腐系数（id → { siphon = 私吞倍率, expose = 暴露修正, extort = 加征倍率 }）
---   siphon：>1 贪得多，<1 贪得少（**任何性格都能贪，只是多少不同**）
---   expose：正 = 更易被查，负 = 更难被查
---   extort：>1 被定额逼时搜刮得狠，<1 抗得住压力（**2026-10-20 补：加征按性格区分**）
Corruption.TRAIT_MODS = {
    -- 贪婪：贪得多、也搜得狠
    ["贪婪"] = { siphon = 1.50, extort = 1.60 },
    -- 公正：贪得少（**不是不能贪** —— 用户 2026-10-19 明确纠正）；**抗得住定额压力**
    ["公正"] = { siphon = 0.20, extort = 0.20 },
    -- 勤勉：无心贪墨，忙于政务；不愿苛敛
    ["勤勉"] = { siphon = 0.40, extort = 0.50 },
    -- 狡诈：贪得隐蔽（数量不减，难查）；搜刮也讲究
    ["狡诈"] = { siphon = 1.10, expose = -0.20, extort = 1.25 },
    -- 放纵：享乐需钱；被逼就搜
    ["放纵"] = { siphon = 1.25, extort = 1.30 },
    -- 懒惰：懒得贪，也懒得搜刮
    ["懒惰"] = { siphon = 0.50, extort = 0.45 },
    -- 野心勃勃：为上位需要钱；搜刮换政绩
    ["野心勃勃"] = { siphon = 1.20, extort = 1.40 },
    -- 冷酷：不择手段
    ["冷酷"] = { siphon = 1.15, extort = 1.35 },
    -- 清誉：爱惜羽毛；不背苛敛之名
    ["清誉"] = { siphon = 0.30, extort = 0.25 },
    -- 诚实：不屑做假账
    ["诚实"] = { siphon = 0.35, extort = 0.30 },
    -- 谦卑 / 知足：不慕财
    ["谦卑"] = { siphon = 0.50, extort = 0.45 },
    ["知足"] = { siphon = 0.50, extort = 0.45 },
    -- 慷慨：钱散出去
    ["慷慨"] = { siphon = 0.60, extort = 0.55 },
}

--- 汇总某人的贪腐系数（**按人读**，不按势力聚合）
---@param char table|nil
---@return table { siphon = number, expose = number, extort = number }
function Corruption.modsOf(char)
    local out = { siphon = 1.0, expose = 0.0, extort = 1.0 }
    if not char or not char.traits then return out end
    for _, id in ipairs(char.traits) do
        local m = Corruption.TRAIT_MODS[id]
        if m then
            out.siphon = out.siphon * (m.siphon or 1)
            out.expose = out.expose + (m.expose or 0)
            out.extort = out.extort * (m.extort or 1)
        end
    end
    return out
end

--- 某人是否"倾向于贪"（用于 AI / 文案；玩家不受限）
---@param char table|nil
---@return boolean
function Corruption.greedy(char)
    return Corruption.modsOf(char).siphon > 1.0
end

return Corruption
