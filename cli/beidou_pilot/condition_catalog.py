"""从本端 IMG 投影职业技能等级数值和怪物模板亡灵属性；运行时判断留给 Lua。"""

from pathlib import Path

from .backend import Backend
from .catalog import _properties
from .control_lease import atomic_write_text
from .errors import ClientError
from .img_resources import ImgDirectory
from .resources import load_resources


FIELDS = frozenset(
    "x y z time hp mp hpCon mpCon itemCon itemConNo itemConsume moneyCon prop cooltime "
    "bulletConsume bulletCount pad pdd mad mdd acc eva speed jump".split()
)


def _undead_rows(root: Path) -> list[str]:
    rows = []
    for image in sorted(root.glob("???????.img")):
        if not image.stem.isascii() or not image.stem.isdecimal() or int(image.stem) == 0:
            continue
        try:
            info, _ = ImgDirectory(image, single_file=True).read_tree(("info",))
        except (ClientError, OSError, ValueError):
            continue  # 单个模板损坏只让该模板未知，不影响技能和其余模板。
        if info is None or info.tag != "imgdir" or info.find("./*[@name='link']") is not None:
            continue
        undead = _properties(info).get("undead")
        if type(undead) is int and undead in (0, 1):
            rows.append(f"{int(image.stem)}\t{undead}")
    return rows


def prepare(backend: Backend, path: Path, job: int | None) -> None:
    try:
        if type(job) is not int or job // 100 not in (0, 1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15, 20, 21):
            raise ValueError("未识别角色职业")
        # 保留初心者与同系各转的全部等级；不把动画、其他职业或运行时技能表带入初始化。
        game_data = load_resources(backend.root).game_data
        root = game_data / "Skill"
        images = ImgDirectory(root)
        rows = []
        for image in sorted(root.glob("*.img")):
            if not image.stem.isdecimal():
                continue
            group = int(image.stem)
            if group != job // 1000 * 1000 and group // 100 != job // 100:
                continue
            skills, _ = images.read_tree((image.name, "skill"))
            if skills is None:
                continue
            for skill in skills:
                skill_id = int(skill.attrib["name"])
                for level in skill.findall("./imgdir[@name='level']/imgdir"):
                    fields = []
                    for key, value in _properties(level).items():
                        if key not in FIELDS:
                            continue
                        # 原版部分 acc、time 是十进制字符串。
                        if isinstance(value, str):
                            value = int(value)
                        if type(value) is not int:
                            raise ValueError(f"技能 {skill_id} 的 {key} 不是整数")
                        fields.append(f"{key}={value}")
                    if fields:
                        rows.append("\t".join([str(skill_id), level.attrib["name"], *fields]))
        if not rows:
            raise ValueError("未找到客户端技能等级资料")
        undead = _undead_rows(game_data / "Mob")
        header = f"2\t{len(rows)}\t{len(undead)}" if undead else f"1\t{len(rows)}"
        atomic_write_text(path, "\n".join([header, *rows, *undead]) + "\n")
    except (ClientError, OSError, ValueError) as error:
        raise ClientError("condition_catalog_unavailable", "技能静态目录不可用。", {"reason": str(error)}) from error
