"""本地原版 IMG 的静态资料；不读取服务端状态。"""

from functools import cache
import hashlib
from pathlib import Path
import xml.etree.ElementTree as ET

from .backend import ClientError, JsonObject
from .errors import JsonValue
from .img_resources import ImgDirectory
from .resources import load_resources


def _properties(node: ET.Element | None) -> JsonObject:
    result: JsonObject = {}
    if node is not None:
        for child in node:
            value = child.get("value")
            if value is None:
                continue
            if child.tag in {"int", "short", "long"}:
                result[child.attrib["name"]] = int(value)
            elif child.tag in {"float", "double"}:
                result[child.attrib["name"]] = float(value)
            elif child.tag == "string":
                result[child.attrib["name"]] = value
    return result


_EQUIPMENT_SLOTS = {
    100: -1,
    101: -2,
    102: -3,
    103: -4,
    104: -5,
    105: -5,
    106: -6,
    107: -7,
    108: -8,
    109: -10,
    110: -9,
}
_EQUIPMENT_STATS = {
    "strength": "incSTR",
    "dexterity": "incDEX",
    "intelligence": "incINT",
    "luck": "incLUK",
    "max_hp": "incMHP",
    "max_mp": "incMMP",
    "weapon_attack": "incPAD",
    "magic_attack": "incMAD",
    "weapon_defense": "incPDD",
    "magic_defense": "incMDD",
    "accuracy": "incACC",
    "avoidability": "incEVA",
    "hands": "incCraft",
    "speed": "incSpeed",
    "jump": "incJump",
}
_EQUIPMENT_REQUIREMENTS = {
    "level": "reqLevel",
    "job": "reqJob",
    "strength": "reqSTR",
    "dexterity": "reqDEX",
    "intelligence": "reqINT",
    "luck": "reqLUK",
    "pop": "reqPOP",
}
_PERMANENT_EQUIPMENT_EXPIRATION = "150842304000000000"


def _equipment_projection(item_id: int, info: JsonObject, available: bool) -> JsonObject | None:
    if item_id // 1_000_000 != 1:
        return None
    category = item_id // 10_000
    destination_slot = _EQUIPMENT_SLOTS.get(category)
    if destination_slot is None and 121 <= category <= 170:
        destination_slot = -11
    optional_fields = [*_EQUIPMENT_STATS.values(), *_EQUIPMENT_REQUIREMENTS.values()]
    complete = (
        available
        and destination_slot is not None
        and type(info.get("tuc")) is int
        and (destination_slot != -11 or type(info.get("attackSpeed")) is int)
        and all(key not in info or type(info[key]) is int for key in optional_fields)
    )
    return {
        "facts_complete": complete,
        "ordinary": True if complete else None,
        "body_slots": [destination_slot] if destination_slot is not None else [],
        "destination_slot": destination_slot,
        "weapon_category": category if destination_slot == -11 else None,
        "remaining_upgrade_slots": int(info.get("tuc", 0)) if complete else None,
        "upgrade_count": 0 if complete else None,
        "attack_speed": int(info.get("attackSpeed", 0)) if complete and destination_slot == -11 else None,
        # V17 ordinary permanent equipment uses this FILETIME sentinel in live instances.
        "expiration": _PERMANENT_EQUIPMENT_EXPIRATION if complete else None,
        "requirements_known": complete,
        "requirements": {field: int(info.get(source, 0)) for field, source in _EQUIPMENT_REQUIREMENTS.items()}
        if complete
        else {},
        "stats": {field: int(info.get(source, 0)) for field, source in _EQUIPMENT_STATS.items()} if complete else {},
    }


class Catalog:
    def __init__(self, client_root: Path) -> None:
        resources = load_resources(client_root)
        self.root = resources.game_data.resolve()
        self._image_directories: dict[Path, ImgDirectory] = {}
        self._loaded_sources: dict[str, tuple[Path, ...]] = {}

    def _image_directory(self, directory: Path) -> ImgDirectory:
        parser = self._image_directories.get(directory)
        if parser is None:
            parser = ImgDirectory(directory)
            self._image_directories[directory] = parser
        return parser

    @cache
    def _tree(self, relative_path: str) -> ET.Element | None:
        parts = tuple(relative_path.split("/"))
        directories = [self.root / parts[0]]
        if parts[0] == "Map" and (self.root / "Map002").is_dir():
            directories.insert(0, self.root / "Map002")
        for directory in directories:
            if not directory.joinpath(*parts[1:]).is_file():
                continue
            tree, sources = self._image_directory(directory).read_tree(parts[1:], canvases="none")
            if tree is not None:
                self._loaded_sources[relative_path] = sources
                return tree
        return None

    @cache
    def _fingerprint(self, path: Path) -> str:
        try:
            with path.open("rb") as stream:
                return hashlib.file_digest(stream, "sha256").hexdigest()
        except OSError as error:
            raise ClientError(
                "metadata_unreadable", "本地静态资料的文件指纹无法读取。", {"path": str(path), "reason": str(error)}
            ) from error

    def _sources(self, *relative_paths: str) -> JsonObject:
        paths = list(
            dict.fromkeys(
                path for name in relative_paths if name in self._loaded_sources for path in self._loaded_sources[name]
            )
        )
        return {
            "metadata_source": [str(path) for path in paths],
            "metadata_sources": [{"path": str(path), "sha256": self._fingerprint(path)} for path in paths],
            "source_kind": "local-original-img" if paths else "unavailable",
            "runtime_authority": False,
            "resource_version": None,
            "resource_manifest": None,
        }

    @cache
    def _names(self, filename: str) -> dict[int, JsonObject]:
        root = self._tree("String/" + filename + ".img")
        names: dict[int, JsonObject] = {}
        if root is not None:
            for node in root.iter("imgdir"):
                name = node.get("name", "")
                if name.isdecimal():
                    properties = _properties(node)
                    if properties:
                        names[int(name)] = properties
        return names

    def map_name(self, map_id: int) -> str | None:
        value = self._names("Map").get(map_id, {}).get("mapName")
        return value if isinstance(value, str) else None

    def npc_name(self, npc_id: int) -> str | None:
        value = self._names("Npc").get(npc_id, {}).get("name")
        return value if isinstance(value, str) else None

    def monster_name(self, monster_id: int) -> str | None:
        value = self._names("Mob").get(monster_id, {}).get("name")
        return value if isinstance(value, str) else None

    def _map_tree_uncached(self, map_id: int) -> ET.Element | None:
        parts = ("Map", f"Map{map_id // 100000000}", f"{map_id:09d}.img")
        for directory in (self.root / "Map002", self.root / "Map"):
            if not directory.joinpath(*parts).is_file():
                continue
            tree, _ = self._image_directory(directory).read_tree(parts, canvases="none")
            if tree is not None:
                return tree
        return None

    @cache
    def _life_map_index(self) -> tuple[dict[int, tuple[int, ...]], dict[int, tuple[int, ...]]]:
        npc_maps: dict[int, set[int]] = {}
        monster_maps: dict[int, set[int]] = {}
        map_ids = {
            int(path.stem)
            for directory in (self.root / "Map", self.root / "Map002")
            for path in (directory / "Map").glob("Map*/*.img")
            if len(path.stem) == 9 and path.stem.isdecimal()
        }
        for map_id in sorted(map_ids):
            root = self._map_tree_uncached(map_id)
            if root is None:
                continue
            for node in root.findall("./imgdir[@name='life']/imgdir"):
                fields = _properties(node)
                if fields.get("type") == "n":
                    npc_maps.setdefault(int(str(fields["id"])), set()).add(map_id)
                elif fields.get("type") == "m":
                    monster_maps.setdefault(int(str(fields["id"])), set()).add(map_id)
        return (
            {npc_id: tuple(sorted(map_ids)) for npc_id, map_ids in npc_maps.items()},
            {monster_id: tuple(sorted(map_ids)) for monster_id, map_ids in monster_maps.items()},
        )

    @cache
    def maps_with_npc(self, npc_id: int) -> tuple[int, ...]:
        return self._life_map_index()[0].get(npc_id, ())

    @cache
    def maps_with_monster(self, monster_id: int) -> tuple[int, ...]:
        return self._life_map_index()[1].get(monster_id, ())

    def item_name(self, item_id: int) -> str | None:
        filenames = {1: "Eqp", 2: "Consume", 3: "Ins", 4: "Etc", 5: "Cash"}
        filename = filenames.get(item_id // 1000000, "Cash")
        value = self._names(filename).get(item_id, {}).get("name")
        return value if isinstance(value, str) else None

    def _template_info(
        self, relative_path: str, unavailable: list[JsonValue]
    ) -> tuple[ImgDirectory | None, ET.Element | None]:
        path = self.root / relative_path
        try:
            image = ImgDirectory(path, single_file=True)
        except ClientError as error:
            if error.details.get("kind") != "missing_file":
                raise
            unavailable.append(f"missing_file: {relative_path}")
            return None, None
        node, used = image.read_tree(("info",), canvases="none", reference_root=path.parent)
        self._loaded_sources[relative_path] = used or (path,)
        if node is not None:
            if node.tag != "imgdir":
                unavailable.append(
                    f"{relative_path}/info: {node.get('error', 'invalid_node')}: {node.get('reason', node.tag)}"
                )
            for child in node.findall("./*[@error]"):
                unavailable.append(
                    f"{relative_path}/info/{child.get('name')}: {child.get('error')}: {child.get('reason')}"
                )
        return image, node

    def npc(self, npc_id: int) -> JsonObject:
        name = self.npc_name(npc_id)
        sprite_id = npc_id
        visited: set[int] = set()
        click_rect: JsonObject | None = None
        sources = ["String/Npc.img"]
        unavailable: list[JsonValue] = []
        while sprite_id not in visited:
            visited.add(sprite_id)
            relative_path = f"Npc/{sprite_id:07d}.img"
            image, node = self._template_info(relative_path, unavailable)
            if image is None:
                break
            sources.append(relative_path)
            if node is not None and node.tag != "imgdir":
                break
            info = _properties(node)
            keys = ("dcLeft", "dcTop", "dcRight", "dcBottom")
            if all(type(info.get(k)) is int for k in keys):
                click_rect = dict(zip(("left", "top", "right", "bottom"), (info[k] for k in keys)))
                break
            # A failed alias or a non-scalar link is not permission to use this template's own frame.
            link = node.find("./*[@name='link']") if node is not None else None
            if link is not None:
                if link.get("error"):
                    break
                target = link.get("value", "")
                if not target.isdecimal() or len(target) > 7:
                    unavailable.append(f"invalid_link: {relative_path}/info/link")
                    break
                sprite_id = int(target)
                continue
            # Only the idle frame fallback needs bitmap dimensions, within the NPC resource domain.
            frame = None
            failure = None
            for action in ("stand", "stand1"):
                frames, used = image.read_tree((action,), canvases="first", reference_root=image.path.parent)
                if frames is None:
                    continue
                frame = frames.find("canvas")
                if frame is not None:
                    self._loaded_sources[relative_path] += used
                    break
                failed = frames.find("./*[@error]")
                if failed is None and frames.get("error"):
                    failed = frames
                if failed is not None and failure is None:
                    location = action if failed is frames else f"{action}/{failed.get('name')}"
                    failure = f"{relative_path}/{location}: {failed.get('error')}: {failed.get('reason')}"
            if frame is None and failure:
                unavailable.append(failure)
            origin = frame.find("./vector[@name='origin']") if frame is not None else None
            if frame is not None and origin is not None:
                ox, oy = int(origin.attrib["x"]), int(origin.attrib["y"])
                click_rect = {
                    "left": -ox,
                    "top": -oy,
                    "right": int(frame.attrib["width"]) - ox,
                    "bottom": int(frame.attrib["height"]) - oy,
                }
            break
        else:
            unavailable.append(f"link_cycle: Npc/{sprite_id:07d}.img/info/link")
        if name is None:
            unavailable.append("本地静态资料没有该 NPC 名称，保留模板 ID。")
        if click_rect is None:
            unavailable.append("本地静态资料没有该 NPC 的点击范围，保留未知。")
        return {
            "id": npc_id,
            "name": name,
            "click_rect": click_rect,
            **self._sources(*sources),
            "unavailable": unavailable,
        }

    def monster(self, monster_id: int) -> JsonObject:
        name = self.monster_name(monster_id)
        relative_path = f"Mob/{monster_id:07d}.img"
        unavailable: list[JsonValue] = []
        if name is None:
            unavailable.append("本地静态资料没有该怪物名称，保留模板 ID。")
        sources = ["String/Mob.img"]
        image, node = self._template_info(relative_path, unavailable)
        if image is not None:
            sources.append(relative_path)
        info = _properties(node) if node is not None and node.tag == "imgdir" else {}
        if not info:
            unavailable.append("本地静态资料没有该怪物属性。")
        return {
            "id": monster_id,
            "name": name,
            "info": info,
            **self._sources(*sources),
            "unavailable": unavailable,
        }

    @cache
    def map(self, map_id: int) -> JsonObject:
        relative_path = f"Map/Map/Map{map_id // 100000000}/{map_id:09d}.img"
        root = self._tree(relative_path)
        names = self._names("Map").get(map_id, {})
        result: JsonObject = {
            "id": map_id,
            "name": names.get("mapName"),
            "street_name": names.get("streetName"),
            "info": {},
            "portals": [],
            "ropes": [],
            "footholds": [],
            "npcs": [],
            "monsters": [],
            "unavailable": [],
        }
        unavailable: list[JsonValue] = []
        if root is None:
            unavailable.append("本地静态资料没有该地图；不能推断门户或地形。")
        else:
            info = _properties(root.find("./imgdir[@name='info']"))
            result["info"] = info
            if "link" in info:
                unavailable.append("地图包含link引用；当前只返回本图资料，引用地图地形未合并。")
            portals: list[JsonValue] = []
            for node in root.findall("./imgdir[@name='portal']/imgdir"):
                fields = _properties(node)
                portals.append(
                    {
                        "index": int(node.attrib["name"]),
                        "name": fields.get("pn"),
                        "x": fields.get("x"),
                        "y": fields.get("y"),
                        "type": fields.get("pt"),
                        "target_map_id": fields.get("tm"),
                        "target_name": fields.get("tn"),
                        "script": fields.get("script"),
                    }
                )
            result["portals"] = portals
            result["ropes"] = [
                {"index": int(node.attrib["name"]), **_properties(node)}
                for node in root.findall("./imgdir[@name='ladderRope']/imgdir")
            ]
            result["footholds"] = [
                {"id": int(node.attrib["name"]), **_properties(node)}
                for node in root.findall("./imgdir[@name='foothold']/imgdir/imgdir/imgdir")
            ]
            npcs: list[JsonValue] = []
            monsters: list[JsonValue] = []
            for node in root.findall("./imgdir[@name='life']/imgdir"):
                fields = _properties(node)
                template_id = int(str(fields["id"]))
                if fields.get("type") == "n":
                    npcs.append({**fields, "id": template_id, "name": self.npc_name(template_id)})
                elif fields.get("type") == "m":
                    monsters.append({**fields, "id": template_id, "name": self.monster_name(template_id)})
            result["npcs"] = npcs
            result["monsters"] = monsters
        if not names:
            unavailable.append("本地静态资料没有该地图名称，保留地图 ID。")
        result["unavailable"] = unavailable
        sources = [relative_path, "String/Map.img"]
        if result["npcs"]:
            sources.append("String/Npc.img")
        if result["monsters"]:
            sources.append("String/Mob.img")
        return {
            **result,
            "geometry_source": str(self._loaded_sources[relative_path][0])
            if relative_path in self._loaded_sources and self._loaded_sources[relative_path]
            else None,
            **self._sources(*sources),
        }

    @cache
    def item(self, item_id: int) -> JsonObject:
        name = self.item_name(item_id)
        relative_path: str | None = None
        node: ET.Element | None = None
        category = item_id // 1000000
        if category == 1:
            character_root = self.root / "Character"
            source = next(character_root.glob(f"*/{item_id:08d}.img"), None)
            relative_path = (
                "Character/" + str(source.relative_to(character_root))
                if source is not None
                else f"Character/*/{item_id:08d}.img"
            )
            node = self._tree(relative_path)
        else:
            folder = {2: "Consume", 3: "Install", 4: "Etc", 5: "Cash"}.get(category)
            if folder is not None:
                relative_path = f"Item/{folder}/{item_id // 10000:04d}.img"
                root = self._tree(relative_path)
                if root is not None:
                    node = root.find(f"./imgdir[@name='{item_id:08d}']")
        info = _properties(node.find("./imgdir[@name='info']") if node is not None else None)
        requirements = {key: value for key, value in info.items() if key.startswith("req")}
        unavailable: list[JsonValue] = []
        if name is None:
            unavailable.append("本地静态资料没有该物品名称，保留物品 ID。")
        if node is None:
            unavailable.append("本地静态资料没有该物品属性，装备要求和价格未知。")
        sources = ["String/" + {1: "Eqp", 2: "Consume", 3: "Ins", 4: "Etc", 5: "Cash"}.get(category, "Cash") + ".img"]
        if relative_path is not None:
            sources.append(relative_path)
        return {
            "id": item_id,
            "name": name,
            "requirements": requirements,
            "price": info.get("price"),
            "price_kind": "img-base-price-not-current-shop-price",
            "info": info,
            "equipment": _equipment_projection(item_id, info, node is not None),
            "spec": _properties(node.find("./imgdir[@name='spec']") if node is not None else None),
            **self._sources(*sources),
            "unavailable": unavailable,
        }
