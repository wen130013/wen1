-- ============================================================================
-- events.lua — 官方事件数据（原 scripts/data/Events.lua 的 defs 表）
--
-- 2026-12-03 迁移：事件数据从本体搬进「历史事件」模组（100012）。
--   理由：事件逻辑早已在 mods/100012/EventSystem.lua，数据却留在本体 ——
--   关掉模组时这 20 多条数据白占包体，第三方事件模组也没有"自带数据"的样板。
--
-- 本文件只提供**数据**；注册/查询接口仍在本体 scripts/data/Events.lua
--   （Events.add / Events.get 是公共注册口，第三方模组也要用）。
-- ============================================================================

local TimeSystem = require("core.TimeSystem")

-- 月度抽取发生在月初；只限定秋季（本游戏为 7–9 月），不加秋收日门槛。
local function isAutumn()
    return TimeSystem.getSeason() == "秋"
end

local DEFS = {

    -- ---------------------------------------------------------------- 内政
    {
        id = "harvest_good", title = "丰年",
        weight = 12, cond = isAutumn,
        text = "今年风调雨顺，仓廪充实。地方官吏请示：这些余粮该如何处置？",
        choices = {
            {
                text = "入国库（粮草 +120）",
                effects = { { res = "food", add = 120 } },
            },
            {
                text = "赏赐国人（名声 +5）",
                effects = { { res = "prestige", add = 5 },
                            { msg = "国君开仓赏民，国人称颂。" } },
            },
        },
    },
    {
        id = "harvest_bad", title = "歉收",
        weight = 8, cond = isAutumn,
        text = "秋收不佳，仓廪空虚。有大夫进言：不如开仓赈济、减免赋税。",
        choices = {
            {
                text = "开仓减税（粮草 −60，金收入 −5%，持续 12 个月）",
                effects = { { res = "food", add = -60 },
                            { mod = { key = "goldIncome", op = "mul", value = -0.05, months = 12 } },
                            { msg = "朝廷开仓赈济，减免赋税以助国人度荒。" } },
            },
            {
                text = "征集民粮（粮草 +80，名声 −5）",
                effects = { { res = "food", add = 80 }, { res = "prestige", add = -5 },
                            { msg = "朝廷征集民间余粮充实仓廪，国人怨其苛取。" } },
            },
        },
    },

    -- ------------------------------------------------- 变法之议（2026-09-16 重做）
    --   用户设想："事件里出现一个人说他主张什么变法 → 你同不同意 → 同意后
    --   变法面板里就多出这一条"。
    --
    --   ⚠️ 提议人**不是固定名字**（用户："并不是用一些固定的名字，而是随便来一个，
    --      而且他可能是什么官职也可能不是"）→ 本文用占位符，生成时随机取名 + 随机身份：
    --        {who}    = "客卿公孙衍" / "布衣李悝"（身份可能是官职，也可能不是）
    --        {reform} = 变法的名字（见 data/Policies.lua 的 REFORMS）
    --        {desc}   = 变法的效果说明
    --      draft = "reform" 表示"生成时从玩家还没听过的变法里随机挑一条"。
    --
    --   变法全部已知后本条自然不再出现（EventSystem 生成时挑不到就跳过）
    {
        id = "reform_proposal", title = "变法之议",
        weight = 9, once = false,
        speaker = "random",
        draft = "reform",
        text = "{who}上书言事：臣闻「{reform}」之策——{desc}。若行之，可富国强兵。君上意下如何？",
        choices = {
            {
                text = "准（列入变法案）",
                effects = { { reform = "{reform}" },
                            { msg = "{who}所献「{reform}」已列入变法案。" } },
            },
            {
                text = "再议（名声 +2）",
                effects = { { res = "prestige", add = 2 },
                            { msg = "国君未置可否，{who}退下。" } },
            },
        },
    },

    -- ---------------------------------------------------------------- 军事
    {
        -- 2026-09-16：原标题也叫"变法之议"，但它只是临时治军加成、不进变法案，
        --   容易和上面那条搞混 → 改名"整军之议"，并同样用随机提议人
        id = "military_reform", title = "整军之议",
        weight = 6, once = true,
        cond = function(_, f) return f and (f.armySize or 0) > 0 end,
        speaker = "random",
        text = "{who}进言：请整军治武——伍什连坐、军功授爵。此举可强兵，然国内议论纷纷。",
        choices = {
            {
                text = "推行新制（征兵 +15%，持续 24 个月）",
                effects = { { mod = { key = "recruit", op = "mul", value = 0.15, months = 24 } },
                            { msg = "新制推行，军伍为之一新。" } },
            },
            {
                text = "维持旧制（名声 +3）",
                effects = { { res = "prestige", add = 3 },
                            { msg = "国君力排众议，维持旧制。" } },
            },
        },
    },

    -- ============================================================ 地名剧情
    -- 2026-11-07（用户："接事件系统，按地名触发剧情显示"）
    --
    -- 机制：事件声明 places = {"临淄", "营丘", ...}，
    --   EventSystem.pick 会检查玩家是否**拥有其中任意一个地名的省**，
    --   没有就不进抽池 —— 没这块地就不演这段戏。
    --
    -- 文案里可写 {place}，弹窗时替换成玩家实际拥有的那个地名
    --   （见 EventSystem.materialize / firstOwnedPlace）。
    --
    -- ⚠️ 地名来自 gen_chunqiu_map.py 的 PLACES 表（468+ 条真实春秋地名）。
    --   加了新地名要同步这里；反过来，某个地名没被分配到省时，这条事件永远不触发
    --   （不影响其他事件，因为 weight 只在自己可触发时计入）。
    -- ---------------------------------------------------------------------------

    {
        id = "place_linzi_prosperity", title = "临淄之富",
        weight = 7, once = true,
        places = { "临淄", "营丘", "薄姑", "即墨" },
        text = "临淄城中，车毂击、人肩摩，市井之利冠绝东方。管仲请立盐铁之官，通鱼盐之利。",
        choices = {
            {
                text = "准行盐铁之利（金 +200，金收入 +12% 持续 24 月）",
                effects = { { res = "gold", add = 200 },
                            { mod = { key = "goldIncome", op = "mul", value = 0.12, months = 24 } },
                            { msg = "盐铁之利既通，临淄之富甲于诸侯。" } },
            },
            {
                text = "重农抑商（粮草 +150，名声 +4）",
                effects = { { res = "food", add = 150 }, { res = "prestige", add = 4 },
                            { msg = "国君以农为本，仓廪充实，然商贾稍衰。" } },
            },
        },
    },
    {
        id = "place_ying_capital", title = "郢都定鼎",
        weight = 6, once = true,
        places = { "郢", "鄢", "江陵", "丹阳", "鄀" },
        text = "{place}之地，江汉交汇，沃野千里。群臣请营建新都，以镇南方。",
        choices = {
            {
                text = "营建新都（金 −150，粮草 +200，名声 +8）",
                effects = { { res = "gold", add = -150 }, { res = "food", add = 200 },
                            { res = "prestige", add = 8 },
                            { msg = "新都既成，江汉之民归心。" } },
            },
            {
                text = "不营（金 +60）",
                effects = { { res = "gold", add = 60 },
                            { msg = "群臣之议不行，府库得存。" } },
            },
        },
    },
    {
        id = "place_luoyi_royal", title = "洛邑王畿",
        weight = 6, once = true,
        places = { "洛邑", "王城", "成周", "巩", "缑氏" },
        text = "王畿残破，天子威仪不复。诸侯会于{place}，问鼎之轻重者已有人在。",
        choices = {
            {
                text = "尊王攘夷（名声 +12，金 −80）",
                effects = { { res = "prestige", add = 12 }, { res = "gold", add = -80 },
                            { msg = "国君尊奉王室，诸侯侧目。" } },
            },
            {
                text = "问鼎中原（名声 −6，征兵 +15% 持续 18 月）",
                effects = { { res = "prestige", add = -6 },
                            { mod = { key = "recruit", op = "mul", value = 0.15, months = 18 } },
                            { msg = "国君陈兵王畿，楚国问鼎之志已显。" } },
            },
        },
    },
    {
        id = "place_qin_guanzhong", title = "关中沃野",
        weight = 6, once = true,
        places = { "雍", "雍城", "岐", "咸阳", "栎阳", "汧渭之会", "秦邑" },
        text = "{place}之地，八百里秦川，田肥美、民殷富。太史进言：可东向以争天下。",
        choices = {
            {
                text = "垦殖关中（粮草 +250，金收入 +8% 持续 18 月）",
                effects = { { res = "food", add = 250 },
                            { mod = { key = "goldIncome", op = "mul", value = 0.08, months = 18 } },
                            { msg = "关中沃野尽辟，仓廪殷实。" } },
            },
            {
                text = "养马强兵（征兵 +18% 持续 18 月）",
                effects = { { mod = { key = "recruit", op = "mul", value = 0.18, months = 18 } },
                            { msg = "秦地多马，兵势日盛。" } },
            },
        },
    },
    {
        id = "place_jin_fenshui", title = "汾水之会",
        weight = 6, once = true,
        places = { "绛", "故绛", "新绛", "曲沃", "唐", "翼", "平阳", "晋阳" },
        text = "{place}险要，表里山河。大夫请广其城，聚粮秣兵，以图霸业。",
        choices = {
            {
                text = "广城聚粮（金 −120，粮草 +220）",
                effects = { { res = "gold", add = -120 }, { res = "food", add = 220 },
                            { msg = "城郭既广，粮秣充积。" } },
            },
            {
                text = "整军经武（征兵 +14% 持续 24 月，名声 +5）",
                effects = { { mod = { key = "recruit", op = "mul", value = 0.14, months = 24 } },
                            { res = "prestige", add = 5 },
                            { msg = "晋军整肃，戎狄不敢南下。" } },
            },
        },
    },
    {
        id = "place_yan_jicheng", title = "蓟城孤悬",
        weight = 5, once = true,
        places = { "蓟", "下都", "武阳", "临易", "涿", "督亢" },
        text = "{place}孤悬北鄙，山戎屡犯。将士请增戍卒，或与戎狄互市以安边。",
        choices = {
            {
                text = "增戍守边（金 −90，征兵 +20% 持续 18 月）",
                effects = { { res = "gold", add = -90 },
                            { mod = { key = "recruit", op = "mul", value = 0.20, months = 18 } },
                            { msg = "戍卒既增，山戎稍却。" } },
            },
            {
                text = "互市和戎（金 +150，名声 −4）",
                effects = { { res = "gold", add = 150 }, { res = "prestige", add = -4 },
                            { msg = "与戎狄互市，边患稍息，然华夏诸国颇有非议。" } },
            },
        },
    },
    {
        id = "place_song_shangqiu", title = "商丘旧邦",
        weight = 5, once = true,
        places = { "商丘", "睢阳", "砀", "蒙", "萧", "薄" },
        text = "宋为商之后裔，{place}故都犹存殷礼。国人请修先王之祀，以彰旧德。",
        choices = {
            {
                text = "修殷礼（名声 +10，金 −70）",
                effects = { { res = "prestige", add = 10 }, { res = "gold", add = -70 },
                            { msg = "殷礼复修，宋国声望日隆。" } },
            },
            {
                text = "务实稼穑（粮草 +180）",
                effects = { { res = "food", add = 180 },
                            { msg = "国人务农，仓廪渐丰。" } },
            },
        },
    },
    {
        id = "place_wu_gusu", title = "姑苏筑城",
        weight = 5, once = true,
        places = { "吴", "姑苏", "邗", "阳羡", "朱方", "延陵", "干隧" },
        text = "{place}水乡泽国，舟楫之利甲于东南。伍子胥请筑大城、开邗沟，以通江淮之运。",
        choices = {
            {
                text = "筑城开沟（金 −160，金收入 +14% 持续 24 月）",
                effects = { { res = "gold", add = -160 },
                            { mod = { key = "goldIncome", op = "mul", value = 0.14, months = 24 } },
                            { msg = "大城既筑，邗沟既通，舟楫往来如织。" } },
            },
            {
                text = "练舟师（征兵 +16% 持续 18 月）",
                effects = { { mod = { key = "recruit", op = "mul", value = 0.16, months = 18 } },
                            { msg = "吴舟师练成，东南震慑。" } },
            },
        },
    },
    {
        id = "place_yue_kuaiji", title = "会稽之耻",
        weight = 5, once = true,
        places = { "会稽", "山阴", "姑蔑", "句章", "鄞", "余姚" },
        text = "{place}之野，越人尝困于此。国君尝胆卧薪，誓雪前耻。",
        choices = {
            {
                text = "十年生聚（粮草 +200，金收入 −6% 持续 12 月）",
                effects = { { res = "food", add = 200 },
                            { mod = { key = "goldIncome", op = "mul", value = -0.06, months = 12 } },
                            { msg = "十年生聚，十年教训，越人蓄势待发。" } },
            },
            {
                text = "即刻复仇（征兵 +25% 持续 12 月，名声 −5）",
                effects = { { mod = { key = "recruit", op = "mul", value = 0.25, months = 12 } },
                            { res = "prestige", add = -5 },
                            { msg = "越人仓促兴师，国人颇有怨言。" } },
            },
        },
    },
    {
        id = "place_chu_jianghan", title = "江汉之险",
        weight = 4, once = true,
        places = { "鄂渚", "沙羡", "竟陵", "云梦", "蒲骚", "权", "那处" },
        text = "{place}扼江汉之会，舟师可下江东、上巴蜀。楚之群臣请据此以窥中原。",
        choices = {
            {
                text = "控扼江汉（金 −100，征兵 +12% 持续 24 月）",
                effects = { { res = "gold", add = -100 },
                            { mod = { key = "recruit", op = "mul", value = 0.12, months = 24 } },
                            { msg = "江汉既控，楚势北张。" } },
            },
            {
                text = "通商惠工（金 +180）",
                effects = { { res = "gold", add = 180 },
                            { msg = "江汉通商，楚地殷富。" } },
            },
        },
    },

    -- ---------------------------------------------------------------- 外交
    {
        id = "envoy_gift", title = "远邦来使",
        -- 暂缺真实来使国家/外交后续；保留 id、选项和注册接口供旧数据/模组使用。
        weight = 0,
        text = "远方来使献上珍宝，言辞间似有所求。",
        choices = {
            {
                text = "厚赐来使（金 −40，名声 +6）",
                effects = { { res = "gold", add = -40 }, { res = "prestige", add = 6 },
                            { msg = "厚赐来使，远邦称善。" } },
            },
            {
                text = "收下献礼（金 +40）",
                effects = { { res = "gold", add = 40 },
                            { msg = "收下献礼，来使面有难色。" } },
            },
        },
    },
}
-- 导出：供 EventSystem 逐条注册进本体的 Events 表
return DEFS
