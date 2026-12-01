-- Private host lease projection. The marker keeps the controller parked until
-- explicitly removed; the shorter interaction deadline never ends that hold.
local M = {}

function M.read(root, instance_id, controller_id, character_id)
    if not instance_id or not controller_id or not character_id or character_id <= 0 then return end
    local file = io.open(root .. "/workflow-input.conf", "r")
    if not file then return end
    local text = file:read(513)
    file:close()
    if not text or #text > 512 then return end
    local version, kind, token, instance, controller, character, scene, deadline, suffix = text:match(
        "^([12]) (%l+) ([0-9a-f]+) ([%w_-]+) ([0-9a-f]+) (%d+) (%d+) (%d+)([^\n]*)\n$")
    if (kind ~= "quest" and kind ~= "supply") or #token ~= 32 or controller ~= controller_id
        or instance ~= instance_id or tonumber(character) ~= character_id or #scene > 15 or #deadline > 12 then return end
    local equipment_ref
    if version == "2" then
        equipment_ref = suffix:match("^ (eq1|[%w_.|%-]+)$")
        if kind ~= "supply" or not equipment_ref or #equipment_ref > 240 then return end
    elseif suffix ~= "" then return end
    return {kind = kind, token = token, character_id = character_id, equipment_ref = equipment_ref,
        scene_generation = tonumber(scene), expires_at = tonumber(deadline)}
end

return M
