"""从本端 IMG 投影职业技能等级数值；运行时判断留给 Lua。"""

from pathlib import Path

from .backend import Backend
from .catalog import _properties
from .control_lease import atomic_write_text
from .errors import ClientError
from .img_resources import ImgDirectory
from .resources import load_resources
from .rules import skill_jobs


FIELDS = frozenset(
    "x y time hpCon mpCon itemCon itemConNo itemConsume moneyCon prop cooltime "
    "bulletConsume bulletCount pad pdd mad mdd acc eva speed jump".split()
)


def prepare(backend: Backend, path: Path, job: int | None) -> None:
    try:
        if type(job) is not int or job // 100 not in (0, 1, 2, 3, 4, 5, 10, 11, 12, 13, 14, 15, 20, 21):
            raise ValueError("未识别角色职业")
        # 主控内加点会改变等级，转职交接后才重新准备职业路径。
        root = load_resources(backend.root).game_data / "Skill"
        rows = []
        for group in sorted(skill_jobs(job)):
            image_path = root / f"{group:03d}.img"
            if not image_path.is_file():
                continue
            image = ImgDirectory(image_path, single_file=True)
            for name in image.child_names(("skill",)):
                levels, _ = image.read_tree(("skill", name, "level"), canvases="none")
                if levels is None or levels.tag != "imgdir":
                    continue
                skill_id = int(name)
                for level in levels.findall("./imgdir"):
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
        atomic_write_text(path, "\n".join([f"1\t{len(rows)}", *rows]) + "\n")
    except (ClientError, OSError, ValueError) as error:
        raise ClientError("condition_catalog_unavailable", "技能静态目录不可用。", {"reason": str(error)}) from error
