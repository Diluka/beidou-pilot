-- 北斗 00422c2：Etc/Commodity.img 的 OnSale=1、Count=1 单品。SN 只标识候选，
-- CashShop.CashItemFactory.getItem 可以覆盖物品、售价和上下架状态，不能用静态价格下单。
local M = {
    food_id = 2120000, -- String/Consume.img；PetFoodHandler 从消耗栏扣一个，喂饱满度最低的出战宠物。
    potion_skills = { hp = "consumeHP", mp = "consumeMP" },
    presets = {},
    sn = {},
}

-- Character/PetEquip/01812xxx.img/info 的功能标记。全部是穿戴生效的装备，不是 519 技能卷。
-- 按 String/Eqp.img 的前置顺序穿戴：磁铁和拣取袋先于翼靴、天枰、挂件，翼靴先于望远镜。
-- 仅针对单只主宠；药水包与药品栏分开，KeymapChangeHandler 要求非空药品在消耗栏中。
local required, skills = {}, {}
local function ability(name, item_id, sn)
    required[#required + 1] = name
    skills[name] = item_id
    M.sn[item_id] = sn
end

ability("pickupMeso", 1812000, 60100000)
ability("pickupItem", 1812001, 60100004)
ability("consumeHP", 1812002, 60100036)
ability("consumeMP", 1812003, 60100038)
ability("sweepForDrop", 1812004, 60100041)
ability("longRange", 1812005, 60100042)
ability("pickupOthers", 1812006, 60100040)
ability("ignorePickup", 1812007, 60100064)

-- 这些 Item/Pet 本体没有上述内建标记，Pet.createPet 初始 flag=0。功能装备无宠种分支；
-- 另按 Character/PetEquip/01802xxx.img/<pet_id> 选一件同槽外装。不同款式不重复购买。
-- 不纳入召唤时变更物品 ID 的龙蛋和罗伯（SpawnPetProcessor），或未匹配到在售外装的宠物。
local function pet(pet_id, name, sn, outfit_id, outfit_sn)
    M.sn[pet_id] = sn
    M.sn[outfit_id] = outfit_sn
    M.presets[#M.presets + 1] = {
        pet_id = pet_id,
        name = name,
        innate = {},
        required = required,
        skills = skills,
        equipment = { outfit_id },
    }
end

pet(5000003, "小怪猫", 60000003, 1802014, 60100005)
pet(5000000, "褐色小猫", 60000000, 1802006, 60100006)
pet(5000001, "褐色小狗", 60000001, 1802006, 60100006)
pet(5000015, "圣诞鹿", 60000002, 1802006, 60100006)
pet(5000004, "黑色小猫", 60000005, 1802006, 60100006)
pet(5000002, "粉红兔子", 60000006, 1802013, 60100018)
pet(5000005, "白色兔子", 60000008, 1802013, 60100018)
pet(5000007, "黑小猪", 60000010, 1802010, 60100019)
pet(5000008, "熊猫", 60000012, 1802029, 60100027)
pet(5000006, "雪犬", 60000014, 1802016, 60100020)
pet(5000010, "恐龙公主", 60000016, 1802015, 60100021)
pet(5000009, "恐龙王子", 60000018, 1802015, 60100021)
pet(5000011, "猴子", 60000020, 1802017, 60100024)
pet(5000022, "火鸡", 60000022, 1802042, 60100050)
pet(5000012, "小白虎", 60000024, 1802020, 60100032)
pet(5000023, "小企企", 60000026, 1802030, 60100031)
pet(5000025, "小金猪", 60000029, 1802006, 60100006)
pet(5000017, "机器人", 60000031, 1802006, 60100006)
pet(5000020, "小白雪人", 60000033, 1802026, 60100035)
pet(5000024, "蝙蝠怪", 60000035, 1802033, 60100037)
pet(5000036, "鬼灵精怪", 60000038, 1802045, 60100047)
pet(5000041, "雪娃娃", 60000042, 1802053, 60100057)
pet(5000058, "潜水玩具鸭", 60000047, 1802061, 60100067)
pet(5000026, "齐天大圣", 60000048, 1802038, 60100071)
pet(5000042, "花蘑菇仔", 60000078, 1802054, 60100128)
pet(5000066, "啊呜啊呜", 60000104, 1802063, 60100135)
pet(5000039, "刺猬", 60001001, 1802047, 60100052)
pet(5000044, "橙色老虎", 60001002, 1802006, 60100006)
pet(5000045, "臭鼬", 60001003, 1802055, 60100062)
pet(5000034, "黑兔", 60001004, 1802013, 60100018)
pet(5000060, "品克缤", 60001005, 1802062, 60100131)

-- 进店前和续穿只需要商品身份与顺序；不推测实际售价。
function M.items(preset)
    local innate = {}
    for _, name in ipairs(preset.innate) do
        innate[name] = true
    end
    local items = { { kind = "pet", item_id = preset.pet_id } }
    for _, name in ipairs(preset.required) do
        if not innate[name] then
            local id = preset.skills[name]
            if not id then return nil, "incompatible_skill" end
            items[#items + 1] = { kind = "skill", item_id = id, skill = name }
        end
    end
    for _, id in ipairs(preset.equipment) do
        items[#items + 1] = { kind = "equipment", item_id = id }
    end
    for _, item in ipairs(items) do
        item.sn = M.sn[item.item_id]
        if not item.sn then return nil, "offer_unverified" end
    end
    return items
end

-- quotes 只接收当前可购买的已核验点券单品，按物品 ID 索引。复制报价以便后续逐笔复核。
function M.plan(preset, quotes)
    local items, reason = M.items(preset)
    if not items then return nil, reason end
    local total = 0
    for _, item in ipairs(items) do
        local id = item.item_id
        local quote = quotes and quotes[id]
        if not quote or quote.item_id ~= id or quote.sn ~= item.sn then
            return nil, "offer_unverified"
        end
        local price = type(quote.price) == "number" and math.tointeger(quote.price)
        if not price or price <= 0 or price > math.maxinteger - total then return nil, "price_unavailable" end
        item.price = price
        total = total + price
    end
    return { items = items, total = total }
end

return M
