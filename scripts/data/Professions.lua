-- 职业首测规则：只集中本项目数值，不复刻参考游戏的历史参数。
local Professions = {
    roles = { ordinary = "普通人", scholar = "儒生", merchant = "商人" },
    months = 3, wage = 2, publicReserve = 100,
    auditBonus = 0.05, auditMonths = 6,
    scholarLearning = 5, masterLearning = 8, masterTeachingMonths = 24,
    teacherAge = 18, studentAge = 6, students = 3, courseMonths = 6, tuition = 6,
    learningCap = 10, foodReserve = 100, buyPrice = 0.1, sellPrice = 0.15,
    buyLimit = 20, sellLimit = 2, grainMeal = 1, grainMealValue = 0.1,
    guardMorale = 2, moraleCap = 100, rallyRatio = 0.5, budgetLimit = 50,
    taskNames = { work = "本地劳务", study = "长期自学", rest = "休养", mediate = "家族调解",
        govern = "地方治理", inspect = "财政巡查", teach = "儒生授业", student = "随师受业",
        trade = "本地经营", guard = "驻省守备", rally = "安全集结", budget = "国政预算" },
}
return Professions
