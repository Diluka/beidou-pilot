"""本地原版 IMG 的静态资料；不读取服务端状态。"""

from functools import cached_property
import hashlib
from pathlib import Path
from typing import Literal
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
_ITEM_NAMES = {1: "Eqp", 2: "Consume", 3: "Ins", 4: "Etc", 5: "Cash"}
_ITEM_FOLDERS = {2: "Consume", 3: "Install", 4: "Etc", 5: "Cash"}


def item_table(item_id: int) -> str | None:
    return "Pet" if item_id // 10_000 == 500 else _ITEM_NAMES.get(item_id // 1_000_000)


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
        # 同次查询只复用名称表和物品分组；各次返回的来源单独收集。
        self._files: dict[Path, ImgDirectory] = {}

    def _shared_file(self, path: Path) -> ImgDirectory | None:
        image = self._files.get(path)
        if image is None:
            if not path.is_file():
                return None
            image = ImgDirectory(path, single_file=True)
            self._files[path] = image
        return image

    def _fingerprint(self, path: Path) -> str:
        try:
            with path.open("rb") as stream:
                return hashlib.file_digest(stream, "sha256").hexdigest()
        except OSError as error:
            raise ClientError(
                "metadata_unreadable", "本地静态资料的文件指纹无法读取。", {"path": str(path), "reason": str(error)}
            ) from error

    def _sources(self, sources: list[Path]) -> JsonObject:
        paths = list(dict.fromkeys(sources))
        return {
            "metadata_source": [str(path) for path in paths],
            "metadata_sources": [{"path": str(path), "sha256": self._fingerprint(path)} for path in paths],
            "source_kind": "local-original-img" if paths else "unavailable",
            "runtime_authority": False,
            "resource_version": None,
            "resource_manifest": None,
        }

    def name_index(self, filename: str) -> tuple[dict[int, list[JsonObject]], bool]:
        """浅层记录优先，保留同一编号的地区别名。损坏的引用会影响检索完整性。"""
        image = self._shared_file(self.root / f"String/{filename}.img")
        if image is None:
            return {}, False
        root, _ = image.read_tree((), canvases="none", reference_root=image.path.parent)
        if root is None or root.tag != "imgdir":
            return {}, False
        records: dict[int, list[JsonObject]] = {}
        # Map 有地区及 china/chinese 子区，Eqp 有部位，Etc 有同名外层；数字节点以下不再是分组。
        groups = [root]
        for group in groups:
            for node in group.findall("imgdir"):
                key = node.attrib["name"]
                if not key.isdecimal():
                    groups.append(node)
                else:
                    records.setdefault(int(key), []).append(_properties(node))
        return records, bool(records) and root.find(".//*[@error]") is None

    def monster_book(self, monster_id: int) -> tuple[JsonObject, bool]:
        """图鉴是选读资料；未收录与引用损坏不同，不能据此推断掉落。"""
        image = self._shared_file(self.root / "String/MonsterBook.img")
        if image is None:
            return {}, True
        node, _ = image.read_tree(
            (str(monster_id),), canvases="none", reference_root=image.path.parent, children=("episode", "map", "reward")
        )
        if node is None:
            return {}, True
        chapter: JsonObject = {"episode": _properties(node).get("episode")}
        complete = node.tag == "imgdir" and node.find(".//*[@error]") is None
        if node.find("./*[@name='episode']") is not None and not isinstance(chapter["episode"], str):
            complete = False
        for key in ("map", "reward"):
            group = node.find(f"./*[@name='{key}']")
            if group is None:
                continue
            entries = _properties(group)
            ordered = {
                int(k): v for k, v in entries.items() if k.isdecimal() and type(v) is int and 0 <= v <= 999_999_999
            }
            complete &= group.tag == "imgdir" and len(ordered) == len(group)
            chapter[key] = list(dict.fromkeys(ordered[i] for i in sorted(ordered)))
        return chapter, complete

    def _name_record(self, filename: str, identifier: int, sources: list[Path] | None = None) -> JsonObject:
        relative = f"String/{filename}.img"
        image = self._shared_file(self.root / relative)
        if image is None:
            return {}
        if sources is not None:
            sources.append(image.path)
        # 地图名按地区分组，装备在 Eqp/<部位> 下，其他栏在 Etc 下。只取目标 ID 的显示字段。
        key = str(identifier)
        fields = ("mapName", "streetName") if filename == "Map" else ("name",)
        paths = [(key,)]
        if filename == "Map":
            paths.extend((area, key) for area in image.child_names(()) if not area.isdecimal())
            paths.append(("china", "chinese", key))
        elif filename == "Eqp":
            paths.extend(("Eqp", slot, key) for slot in image.child_names(("Eqp",)))
        elif filename == "Etc":
            paths.append(("Etc", key))
        for parts in paths:
            node, used = image.read_tree(parts, canvases="none", reference_root=image.path.parent, children=fields)
            if node is not None and node.tag == "imgdir":
                if sources is not None:
                    sources.extend(used)
                return _properties(node)
        return {}

    def map_name(self, map_id: int) -> str | None:
        value = self._name_record("Map", map_id).get("mapName")
        return value if isinstance(value, str) else None

    def npc_name(self, npc_id: int, sources: list[Path] | None = None) -> str | None:
        value = self._name_record("Npc", npc_id, sources).get("name")
        return value if isinstance(value, str) else None

    def monster_name(self, monster_id: int, sources: list[Path] | None = None) -> str | None:
        value = self._name_record("Mob", monster_id, sources).get("name")
        return value if isinstance(value, str) else None

    @cached_property
    def _life_map_index(self) -> tuple[dict[int, tuple[int, ...]], dict[int, tuple[int, ...]]]:
        npc_maps: dict[int, set[int]] = {}
        monster_maps: dict[int, set[int]] = {}
        # 按图选择覆盖版本。全图反查只保留刷点索引，不收集地形或长期持有 IMG。
        maps = {
            int(path.stem): path
            for directory in (self.root / "Map", self.root / "Map002")
            for path in (directory / "Map").glob("Map*/*.img")
            if len(path.stem) == 9 and path.stem.isdecimal()
        }
        for map_id, path in sorted(maps.items()):
            image = ImgDirectory(path, single_file=True)
            life, _ = image.read_tree(("life",), canvases="none", reference_root=path.parents[2])
            if life is None:
                continue
            for node in life.findall("imgdir"):
                fields = _properties(node)
                if fields.get("type") == "n":
                    npc_maps.setdefault(int(str(fields["id"])), set()).add(map_id)
                elif fields.get("type") == "m":
                    monster_maps.setdefault(int(str(fields["id"])), set()).add(map_id)
        return (
            {npc_id: tuple(sorted(map_ids)) for npc_id, map_ids in npc_maps.items()},
            {monster_id: tuple(sorted(map_ids)) for monster_id, map_ids in monster_maps.items()},
        )

    def maps_with_npc(self, npc_id: int) -> tuple[int, ...]:
        return self._life_map_index[0].get(npc_id, ())

    def maps_with_monster(self, monster_id: int) -> tuple[int, ...]:
        return self._life_map_index[1].get(monster_id, ())

    def item_name(self, item_id: int, sources: list[Path] | None = None) -> str | None:
        filename = item_table(item_id) or "Cash"
        value = self._name_record(filename, item_id, sources).get("name")
        return value if isinstance(value, str) else None

    def consume_properties(self, item_id: int, section: Literal["info", "spec"]) -> JsonObject:
        """药栏只需恢复值，弹药核价只需容量和单价。两者均不依赖名称和文件指纹。"""
        image = self._shared_file(self.root / f"Item/Consume/{item_id // 10000:04d}.img")
        if image is None:
            return {}
        fields = ("hp", "mp", "hpR", "mpR") if section == "spec" else ("slotMax", "unitPrice")
        node, _ = image.read_tree(
            (f"{item_id:08d}", section), canvases="none", reference_root=self.root / "Item", children=fields
        )
        return _properties(node) if node is not None and node.tag == "imgdir" else {}

    def _template_info(
        self, relative_path: str, unavailable: list[JsonValue], sources: list[Path]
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
        sources.extend(used or (path,))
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
        sources: list[Path] = []
        name = self.npc_name(npc_id, sources)
        sprite_id = npc_id
        visited: set[int] = set()
        click_rect: JsonObject | None = None
        unavailable: list[JsonValue] = []
        while sprite_id not in visited:
            visited.add(sprite_id)
            relative_path = f"Npc/{sprite_id:07d}.img"
            image, node = self._template_info(relative_path, unavailable, sources)
            if image is None:
                break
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
                    sources.extend(used)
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
            **self._sources(sources),
            "unavailable": unavailable,
        }

    def monster(self, monster_id: int) -> JsonObject:
        sources: list[Path] = []
        name = self.monster_name(monster_id, sources)
        relative_path = f"Mob/{monster_id:07d}.img"
        unavailable: list[JsonValue] = []
        if name is None:
            unavailable.append("本地静态资料没有该怪物名称，保留模板 ID。")
        _, node = self._template_info(relative_path, unavailable, sources)
        info = _properties(node) if node is not None and node.tag == "imgdir" else {}
        if not info:
            unavailable.append("本地静态资料没有该怪物属性。")
        return {
            "id": monster_id,
            "name": name,
            "info": info,
            **self._sources(sources),
            "unavailable": unavailable,
        }

    def map(self, map_id: int) -> JsonObject:
        suffix = f"Map/Map{map_id // 100000000}/{map_id:09d}.img"
        root = None
        geometry: tuple[Path, ...] = ()
        for directory in (self.root / "Map002", self.root / "Map"):
            path = directory / suffix
            if path.is_file():
                root, geometry = ImgDirectory(path, single_file=True).read_tree(
                    (),
                    canvases="none",
                    reference_root=directory,
                    children=("info", "portal", "ladderRope", "foothold", "life"),
                )
                break
        sources = list(geometry)
        names = self._name_record("Map", map_id, sources)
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
            labels: dict[tuple[str, int], str | None] = {}
            life = root.find("./*[@name='life']")
            if life is not None and (life.tag != "imgdir" or life.find(".//*[@error]") is not None):
                unavailable.append("地图刷点存在无法读取的引用。")
            for node in root.findall("./imgdir[@name='life']/imgdir"):
                fields = _properties(node)
                template_id = int(str(fields["id"]))
                kind = fields.get("type")
                if kind not in ("n", "m"):
                    continue
                key = (kind, template_id)
                if key not in labels:
                    lookup = self.npc_name if kind == "n" else self.monster_name
                    labels[key] = lookup(template_id, sources)
                entities = npcs if kind == "n" else monsters
                entities.append({**fields, "id": template_id, "name": labels[key]})
            result["npcs"] = npcs
            result["monsters"] = monsters
        if not names:
            unavailable.append("本地静态资料没有该地图名称，保留地图 ID。")
        result["unavailable"] = unavailable
        return {
            **result,
            "geometry_source": str(geometry[0]) if geometry else None,
            **self._sources(sources),
        }

    def _equipment_data(self, item_id: int, sections: tuple[str, ...]) -> tuple[ET.Element | None, tuple[Path, ...]]:
        root = self.root / "Character"
        source = next(root.glob(f"*/{item_id:08d}.img"), None)
        if source is None:
            return None, ()
        return ImgDirectory(source, single_file=True).read_tree(
            (), canvases="none", reference_root=root, children=sections
        )

    def equipment_requirements(self, item_id: int) -> JsonObject:
        node, _ = self._equipment_data(item_id, ("info",))
        info = _properties(node.find("./imgdir[@name='info']") if node is not None else None)
        return {key: value for key, value in info.items() if key.startswith("req")}

    def item(self, item_id: int) -> JsonObject:
        sources: list[Path] = []
        name = self.item_name(item_id, sources)
        node: ET.Element | None = None
        category = item_id // 1000000
        if category == 1:
            node, used = self._equipment_data(item_id, ("info", "spec"))
            sources.extend(used)
        elif item_table(item_id) == "Pet":
            path = self.root / f"Item/Pet/{item_id:07d}.img"
            if path.is_file():
                node, used = ImgDirectory(path, single_file=True).read_tree(
                    (), canvases="none", reference_root=self.root / "Item", children=("info",)
                )
                sources.extend(used or (path,))
        elif folder := _ITEM_FOLDERS.get(category):
            path = self.root / f"Item/{folder}/{item_id // 10000:04d}.img"
            image = self._shared_file(path)
            if image is not None:
                node, used = image.read_tree(
                    (f"{item_id:08d}",), canvases="none", reference_root=self.root / "Item", children=("info", "spec")
                )
                sources.extend(used or (path,))
                if node is not None and node.tag != "imgdir":
                    node = None
        info = _properties(node.find("./imgdir[@name='info']") if node is not None else None)
        requirements = {key: value for key, value in info.items() if key.startswith("req")}
        unavailable: list[JsonValue] = []
        if name is None:
            unavailable.append("本地静态资料没有该物品名称，保留物品 ID。")
        if node is None:
            unavailable.append("本地静态资料没有该物品属性，装备要求和价格未知。")
        elif node.find(".//*[@error]") is not None:
            unavailable.append("物品属性存在无法读取的引用。")
        return {
            "id": item_id,
            "name": name,
            "requirements": requirements,
            "price": info.get("price"),
            "price_kind": "img-base-price-not-current-shop-price",
            "info": info,
            "equipment": _equipment_projection(item_id, info, node is not None),
            "spec": _properties(node.find("./imgdir[@name='spec']") if node is not None else None),
            **self._sources(sources),
            "unavailable": unavailable,
        }
