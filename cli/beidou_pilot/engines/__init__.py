"""已验证客户端读数与受控动作的内部实现。"""

import argparse
from typing import Never


class ReadParser(argparse.ArgumentParser):
    """供常驻调用方复用引擎参数规则，不向进程标准流输出或退出。"""

    def error(self, message: str) -> Never:
        raise argparse.ArgumentError(None, message)


def engine_parser(description: str | None, arguments: tuple[str, ...] | None) -> argparse.ArgumentParser:
    if arguments is None:
        return argparse.ArgumentParser(description=description)
    return ReadParser(description=description, add_help=False)
