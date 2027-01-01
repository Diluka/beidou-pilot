"""角色唯一配置边界。供宿主启动器、Web、迁移工具和 GUI 容器共用。"""

from dataclasses import dataclass, field, replace
import json
import os
from pathlib import Path
import stat
import sys
import tempfile

try:
    import yaml
except ModuleNotFoundError:
    raise SystemExit("工作台需要 PyYAML 6，请按工作台指南安装。") from None

MODULES = (
    "hunt",
    "potions",
    "buffs",
    "refuge",
    "restock",
    "sell_items",
    "sell_equipment",
    "buy_equipment",
    "equip",
    "ap",
    "sp",
    "advance",
    "revive",
    "return_trip",
    "pet",
    "pet_buy",
    "cash",
    "rewards",
    "travel",
    "paid_travel",
    "scroll",
    "party",
    "coordination",
    "chat",
    "quest",
    "lpq",
    "metrics",
    "map_heat",
    "buff_items",
    "manuals",
    "expand",
)
TARGETS = frozenset((112, 122, 132, 212, 222, 232, 312, 322, 412, 422, 512, 522))


@dataclass(frozen=True)
class Account:
    username: str = field(repr=False)
    password: str | None = field(default=None, repr=False)
    character_id: int | None = None

    def fields(self, *, snapshot: bool = False) -> dict[str, str | int]:
        data: dict[str, str | int] = {"username": self.username}
        if self.password is not None or snapshot:
            data["password"] = self.password or "123456"
        if self.character_id is not None:
            data["character_id"] = self.character_id
        return data


@dataclass(frozen=True)
class Config:
    account: Account
    management: tuple[str, ...] = ()
    target_job: int | None = None
    # 保存批次从同一份文件的时间戳取得，不写回用户配置。
    generation: str = field(default="", compare=False)

    def public(self):
        return {
            "characterId": self.account.character_id,
            "enabled": list(self.management),
            "targetJob": self.target_job,
            "revision": f"{','.join(self.management)}:{self.target_job or 0}:{self.generation}",
        }


class _Loader(yaml.SafeLoader):
    # 重复键不能默默覆盖账号或模块授权。
    def construct_mapping(self, node, deep=False):
        mapping = {}
        for key_node, value_node in node.value:
            key = self.construct_object(key_node, deep=deep)
            if not isinstance(key, str) or key in mapping:
                raise ValueError("config.yml 的键必须为不重复的文本。")
            value = self.construct_object(value_node, deep=deep)
            # YAML 1.1 会把 0123 当作八进制 83，不能因此选到同一账号下的另一个角色。
            if type(value) is int and str(value) != value_node.value:
                raise ValueError("编号必须使用不带前导零的十进制整数。")
            mapping[key] = value
        return mapping


def validate(data: object) -> Config:
    if not isinstance(data, dict) or data.keys() - {"account", "bot"}:
        raise ValueError("config.yml 只接受 account 和 bot。")
    account = data.get("account")
    if not isinstance(account, dict) or account.keys() - {"username", "password", "character_id"}:
        raise ValueError("account 只接受 username、password 和 character_id。")
    for name in ("username", "password"):
        if name == "password" and name not in account:
            continue
        value = account.get(name)
        if not isinstance(value, str) or not value.strip() or not value.isprintable():
            raise ValueError(f"account.{name} 必须是非空文本；数字等请加引号。")
    cid = account.get("character_id")
    if "character_id" in account and (type(cid) is not int or not 1 <= cid < 2**31):
        raise ValueError("account.character_id 必须是正整数角色编号。")
    bot = data.get("bot", {})
    if not isinstance(bot, dict) or bot.keys() - {"target_job", "management"}:
        raise ValueError("bot 只接受 target_job 和 management。")
    enabled = bot.get("management", [])
    if not isinstance(enabled, list) or any(key not in MODULES for key in enabled) or len(set(enabled)) != len(enabled):
        raise ValueError("bot.management 必须是已知模块列表，不能有重复项。")
    target = bot.get("target_job")
    if target is not None and (type(target) is not int or target not in TARGETS):
        raise ValueError("bot.target_job 必须是支持的四转职业编号。")
    if target is None and ("advance" in enabled or "sp" in enabled):
        raise ValueError("开启自动转职或分配技能点时须指定 bot.target_job。")
    return Config(Account(**account), tuple(key for key in MODULES if key in enabled), target)


def _private_file(path: Path) -> os.stat_result:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("账号及工作台配置须为权限 0600 的普通文件，不能是链接。")
    return info


def load(directory: Path) -> Config:
    path = directory / "config.yml"
    _private_file(path)
    try:
        with path.open(encoding="utf-8") as stream:
            generation = f"{os.fstat(stream.fileno()).st_mtime_ns:016x}"
            data = yaml.load(stream, Loader=_Loader)
    except (yaml.YAMLError, UnicodeError, RecursionError, ValueError, OverflowError):
        # 解析器的原始错误可能包含账号或密码所在的整行。
        raise ValueError("config.yml 无法解析，请检查 YAML 格式、重复键和十进制编号（不带前导零）。") from None
    return replace(validate(data), generation=generation)


def write(directory: Path, config: Config, *, create: bool = False) -> None:
    bot: dict[str, list[str] | int] = {"management": list(config.management)}
    if config.target_job is not None:
        bot["target_job"] = config.target_job
    content = yaml.safe_dump({"account": config.account.fields(), "bot": bot}, allow_unicode=True, sort_keys=False)
    path = directory / "config.yml"
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=directory, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(content)
            stream.flush()
            if create:
                os.link(temporary, path)
            else:
                temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def _command(command: str, directory: Path, *args: str):
    if command == "bindings":
        result: list[int | None] = []
        for folder in (directory, *map(Path, args)):
            try:
                result.append(load(folder).account.character_id)
            except (OSError, ValueError):
                result.append(None)  # 单个角色不可核实，不影响其他工作台。
        return result
    if command == "create":
        config = validate({"account": json.load(sys.stdin)})
        write(directory, config, create=True)
        return load(directory).public()
    config = load(directory)
    if command == "show":
        return config.public()
    if command == "snapshot":
        if sys.stdout.isatty():
            raise ValueError("账号快照仅供工作台内部使用，不能直接输出到终端。")
        return config.account.fields(snapshot=True)
    if command == "save":
        request = json.load(sys.stdin)
        if not isinstance(request, dict) or request.keys() != {"enabled", "targetJob", "revision"}:
            raise ValueError("请完整提交托管模块、目标职业和原设置版本。")
        if request["revision"] != config.public()["revision"]:
            raise ValueError("工作台配置已变化，请刷新后重新核对角色和托管授权。")
        config = validate(
            {
                "account": config.account.fields(),
                "bot": {
                    "management": request["enabled"],
                    "target_job": request["targetJob"],
                },
            }
        )
        write(directory, config)
        return load(directory).public()
    if command not in {"matches", "bind"} or len(args) != (2 if command == "bind" else 1):
        raise ValueError("工作台配置操作无效。")
    snapshot = Path(args[0])
    _private_file(snapshot)
    original = json.loads(snapshot.read_text(encoding="utf-8"))
    expected = config.account.fields(snapshot=True)
    if command == "matches":
        if expected != original:
            raise ValueError("账号绑定与本次运行不一致。")
        return None
    cid = int(args[1])
    if not 1 <= cid < 2**31 or expected.pop("character_id", cid) != cid or expected != original:
        raise ValueError("账号或角色绑定已经变化，未写入。")
    if config.account.character_id is None:
        write(directory, replace(config, account=replace(config.account, character_id=cid)))
    return None


if __name__ == "__main__":
    try:
        if len(sys.argv) < 3:
            raise ValueError("需要配置操作和角色工作台目录。")
        output = _command(sys.argv[1], Path(sys.argv[2]), *sys.argv[3:])
        if output is not None:
            print(json.dumps(output, ensure_ascii=False))
    except (OSError, UnicodeError, json.JSONDecodeError):
        print("无法访问工作台配置或解析提交内容，请检查 config.yml、文件权限和输入。", file=sys.stderr)
        raise SystemExit(2)
    except ValueError as error:
        print(error, file=sys.stderr)
        raise SystemExit(2)
