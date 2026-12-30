"""Read BeiDou IMG files in this process using a standalone decoder.

The local shared library decodes disk files; it does not connect to a running
GUI client, load the GUI bridge DLL, or query a game server.
"""

from ctypes import (
    CDLL,
    POINTER,
    Structure,
    byref,
    c_char_p,
    c_double,
    c_int,
    c_int32,
    c_int64,
    c_size_t,
    c_uint16,
    c_uint32,
    c_void_p,
    create_string_buffer,
    string_at,
)
from functools import cache
import os
from pathlib import Path
from typing import Literal
import weakref
import xml.etree.ElementTree as ET

from .errors import ClientError

CanvasPolicy = Literal["none", "first", "all"]


class _NodeInfo(Structure):
    _fields_ = [
        ("name_string_id", c_uint32),
        ("children", c_uint32),
        ("value_string_id", c_uint32),
        ("source_file_id", c_uint32),
        ("source_order", c_uint32),
        ("bitmap_id", c_uint32),
        ("audio_id", c_uint32),
        ("audio_length", c_uint32),
        ("child_count", c_uint16),
        ("type", c_uint16),
        ("bitmap_width", c_uint16),
        ("bitmap_height", c_uint16),
        ("integer", c_int64),
        ("real", c_double),
        ("vector_x", c_int32),
        ("vector_y", c_int32),
    ]


@cache
def _library() -> CDLL:
    configured = os.environ.get("BEIDOU_IMG_LIBRARY")
    root = Path(__file__).resolve().parents[2]
    candidates = (
        [Path(configured).expanduser()]
        if configured
        else [
            root / "shared/img/build/libbeidou-img.so",
            root / "lib/libbeidou-img.so",
        ]
    )
    path = next((candidate.resolve() for candidate in candidates if candidate.is_file()), None)
    if path is None:
        raise ClientError(
            "img_parser_unavailable",
            "共享 IMG 解析库不可用。",
            {"configured_library": configured, "searched": [str(candidate) for candidate in candidates]},
        )
    try:
        library = CDLL(str(path))
    except OSError as error:
        raise ClientError(
            "img_parser_unavailable", "共享 IMG 解析库无法载入。", {"path": str(path), "reason": str(error)}
        ) from error
    if not hasattr(library, "beidou_img_directory_open_checked") or not hasattr(
        library, "beidou_img_file_open_checked"
    ):
        raise ClientError(
            "img_parser_unavailable", "共享 IMG 解析库版本不匹配，请按当前提交重新构建。", {"path": str(path)}
        )
    library.beidou_img_directory_open_checked.argtypes = [c_char_p, c_int, POINTER(c_void_p), c_char_p, c_size_t]
    library.beidou_img_directory_open_checked.restype = c_char_p
    library.beidou_img_file_open_checked.argtypes = [c_char_p, POINTER(c_void_p), c_char_p, c_size_t]
    library.beidou_img_file_open_checked.restype = c_char_p
    library.beidou_img_directory_close.argtypes = [c_void_p]
    library.beidou_img_directory_close.restype = None
    library.beidou_img_directory_node_count.argtypes = [c_void_p]
    library.beidou_img_directory_node_count.restype = c_size_t
    library.beidou_img_directory_string_count.argtypes = [c_void_p]
    library.beidou_img_directory_string_count.restype = c_size_t
    library.beidou_img_directory_source_count.argtypes = [c_void_p]
    library.beidou_img_directory_source_count.restype = c_size_t
    library.beidou_img_directory_node.argtypes = [c_void_p, c_size_t, POINTER(_NodeInfo)]
    library.beidou_img_directory_node.restype = c_int
    library.beidou_img_directory_string.argtypes = [c_void_p, c_size_t, POINTER(c_size_t)]
    library.beidou_img_directory_string.restype = c_void_p
    library.beidou_img_directory_source.argtypes = [c_void_p, c_size_t, POINTER(c_size_t)]
    library.beidou_img_directory_source.restype = c_void_p
    return library


class ImgDirectory:
    def __init__(self, path: Path, *, single_file: bool = False) -> None:
        self.path = path
        self._single_file = single_file
        self._library = _library()
        self._handle = c_void_p()
        error = create_string_buffer(4096)
        # 结构读取只打开指定文件。跨文件几何引用需要单独指定允许的目录。
        if single_file:
            failure = self._library.beidou_img_file_open_checked(
                os.fsencode(path), byref(self._handle), error, len(error)
            )
        else:
            failure = self._library.beidou_img_directory_open_checked(
                os.fsencode(path), 0, byref(self._handle), error, len(error)
            )
        if failure:
            raise ClientError(
                "metadata_unreadable",
                "原版 IMG 资料无法读取。",
                {"path": str(path), "reason": error.value.decode(errors="replace"), "kind": failure.decode()},
            )
        self._finalizer = weakref.finalize(self, self._library.beidou_img_directory_close, self._handle)
        self._node_count = self._library.beidou_img_directory_node_count(self._handle)
        self._string_count = self._library.beidou_img_directory_string_count(self._handle)
        self._strings: dict[int, str] = {}
        self._sources = tuple(
            Path(self._read_path(self._library.beidou_img_directory_source, index))
            for index in range(self._library.beidou_img_directory_source_count(self._handle))
        )

    def summary(self) -> dict[str, int]:
        return {"nodes": self._node_count, "strings": self._string_count, "sources": len(self._sources)}

    def _read_path(self, getter, index: int) -> str:
        length = c_size_t()
        pointer = getter(self._handle, index, byref(length))
        return string_at(pointer, length.value).decode("utf-8")

    def _string(self, index: int) -> str:
        if index not in self._strings:
            self._strings[index] = self._read_path(self._library.beidou_img_directory_string, index)
        return self._strings[index]

    def _node(self, index: int) -> _NodeInfo:
        if index >= self._node_count:
            raise ClientError("metadata_unreadable", "原版 IMG 解析器返回了无效节点索引。", {"path": str(self.path)})
        result = _NodeInfo()
        if not self._library.beidou_img_directory_node(self._handle, index, byref(result)):
            raise ClientError("metadata_unreadable", "原版 IMG 解析器无法读取节点。", {"path": str(self.path)})
        return result

    def _find_child(self, parent: _NodeInfo, name: str) -> int | None:
        first = parent.children
        last = first + parent.child_count
        while first < last:
            middle = (first + last) // 2
            candidate = self._node(middle)
            candidate_name = self._string(candidate.name_string_id)
            if candidate_name < name:
                first = middle + 1
            else:
                last = middle
        if first == parent.children + parent.child_count:
            return None
        return first if self._string(self._node(first).name_string_id) == name else None

    def _lookup(self, parts: tuple[str, ...]) -> tuple[int, int] | None:
        # An intermediate alias can point to a directory in another file. Let the query
        # resolve it with the same root and cycle checks as an alias on the final node.
        index = 0
        for offset, part in enumerate(parts):
            parent = self._node(index)
            if parent.type == 7:
                return index, offset
            child = self._find_child(parent, part)
            if child is None:
                return None
            index = child
        return index, len(parts)

    def child_names(self, parts: tuple[str, ...]) -> tuple[str, ...]:
        """Enumerate just the direct keys in this file, without expanding their values."""
        found = self._lookup(parts)
        if found is None or found[1] != len(parts):
            return ()
        parent = self._node(found[0])
        return tuple(
            self._string(self._node(index).name_string_id)
            for index in range(parent.children, parent.children + parent.child_count)
        )

    def read_tree(
        self,
        parts: tuple[str, ...],
        *,
        canvases: CanvasPolicy = "all",
        reference_root: Path | None = None,
        children: tuple[str, ...] | None = None,
    ) -> tuple[ET.Element | None, tuple[Path, ...]]:
        """Project a subtree or selected immediate branches. External files require an explicit root."""
        found = self._lookup(parts)
        if found is None:
            return None, ()
        index, consumed = found
        query = _TreeRead(self, canvases, reference_root)
        tree = query.element(self, index, parts[: max(0, consumed - 1)], parts[consumed:], children)
        return tree, tuple(query.sources)


class _TreeRead:
    """A projection owns its dependency handles only while building the requested subtree."""

    def __init__(self, image: ImgDirectory, canvases: CanvasPolicy, reference_root: Path | None) -> None:
        self.canvases = canvases
        self.sources: dict[Path, None] = {}
        self.files: dict[Path, ImgDirectory] = {}
        self.active: set[tuple[ImgDirectory, int]] = set()
        self.root = image.path
        self.allow_external = not image._single_file or reference_root is not None
        if image._single_file and (canvases != "none" or reference_root is not None):
            self.root = (reference_root or image.path.parent).resolve()
            file = image.path.resolve()
            if not file.is_relative_to(self.root):
                raise ValueError("IMG is outside the reference root")
            self.files[file] = image

    def _target(
        self, image: ImgDirectory, node: _NodeInfo, path: tuple[str, ...], kind: str, target: str
    ) -> tuple[ImgDirectory, tuple[str, ...]]:
        detail = f"{kind}: {target}"
        parts = tuple(target.split("/"))
        if any(not part or part == "." for part in parts) or any(c in target for c in ("\\", ":", "\0")):
            raise ClientError("invalid_link", detail)
        if kind in ("uol", "_inlink"):
            source = image._sources[node.source_file_id]
            file_parts = (source.resolve() if image._single_file else source).relative_to(self.root).parts
            if kind == "_inlink":
                parts = file_parts + parts
            else:
                base = (file_parts + path if image._single_file else path)[:-1]
                while parts and parts[0] == "..":
                    if not base:
                        raise ClientError("out_of_scope", detail)
                    base, parts = base[:-1], parts[1:]
                parts = base + parts
        elif parts[0] == self.root.name:
            parts = parts[1:]
        if ".." in parts:
            raise ClientError("out_of_scope", detail)
        split = next((i + 1 for i, part in enumerate(parts) if part.endswith(".img")), 0)
        if not split or split == len(parts):
            raise ClientError("invalid_link", detail)
        if not image._single_file:
            if image._lookup(parts[:split]) is None:
                raise ClientError("missing_file", detail)
            return image, parts
        file = self.root.joinpath(*parts[:split])
        if file not in self.files:
            if not self.allow_external:
                raise ClientError("out_of_scope", detail)
            try:
                file = file.resolve()
            except OSError as error:
                raise ClientError("io_error", f"{detail}: {error}") from error
            if not file.is_relative_to(self.root):
                raise ClientError("out_of_scope", detail)
            if file not in self.files:
                self.files[file] = ImgDirectory(file, single_file=True)
        return self.files[file], parts[split:]

    def _follow(
        self, image: ImgDirectory, index: int, node: _NodeInfo, path: tuple[str, ...], suffix: tuple[str, ...]
    ) -> tuple[ImgDirectory, _NodeInfo, tuple[str, ...]]:
        # UOL aliases the whole node. Canvas links borrow dimensions, never the target's origin or delay.
        visited: set[tuple[ImgDirectory, int]] = set()
        frame = None
        while node.type == 7 or (node.type == 8 and self.canvases != "none"):
            if (image, index) in visited:
                raise ClientError("link_cycle", "/".join(path))
            visited.add((image, index))
            if node.type == 7:
                kind, target = "uol", image._string(node.value_string_id)
            else:
                if frame is None:
                    frame = image, node, path
                for kind in ("source", "_outlink", "_inlink"):
                    child = image._find_child(node, kind)
                    if child is not None:
                        link = image._node(child)
                        if link.type != 3:
                            raise ClientError("invalid_link", f"{kind}: expected a string")
                        target = image._string(link.value_string_id)
                        break
                else:
                    raise ClientError("invalid_link", "/".join(path))

            image, parts = self._target(image, node, path, kind, target)
            path = parts + suffix
            found = image._lookup(path)
            if found is None:
                raise ClientError("missing_node", f"{kind}: {target}")
            index, consumed = found
            path, suffix = path[:consumed], path[consumed:]
            node = image._node(index)
        if frame is not None:
            if node.type != 5:
                raise ClientError("invalid_dimensions" if node.type == 9 else "not_canvas", f"{kind}: {target}")
            self.sources[image._sources[node.source_file_id]] = None
            image, local, path = frame
            local.type = 5
            local.bitmap_width, local.bitmap_height = node.bitmap_width, node.bitmap_height
            node = local
        return image, node, path

    def element(
        self,
        image: ImgDirectory,
        index: int,
        parent: tuple[str, ...],
        suffix: tuple[str, ...] = (),
        children: tuple[str, ...] | None = None,
    ) -> ET.Element:
        node = image._node(index)
        name = image._string(node.name_string_id)
        path = (*parent, name) if index else ()
        attributes = {"name": suffix[-1] if suffix else name, "sourceOrder": str(node.source_order)}
        if node.source_file_id != 0xFFFFFFFF:
            self.sources[image._sources[node.source_file_id]] = None
        if (node.type == 7 and (self.allow_external or self.canvases != "none")) or (
            node.type == 8 and self.canvases != "none"
        ):
            try:
                image, node, path = self._follow(image, index, node, path, suffix)
            except ClientError as error:
                attributes["error"] = str(error.details.get("kind", error.code))
                attributes["reason"] = str(error.details.get("reason", error.message))
            else:
                self.sources[image._sources[node.source_file_id]] = None
        if node.type in (5, 8, 9) and self.canvases == "none":
            return ET.Element("canvas_meta", attributes)
        if node.type == 9:
            return ET.Element("invalid_canvas", {**attributes, "error": "invalid_dimensions", "reason": "/".join(path)})
        if node.type == 1:
            element = ET.Element("long", {**attributes, "value": str(node.integer)})
        elif node.type == 2:
            element = ET.Element("double", {**attributes, "value": repr(node.real)})
        elif node.type == 3:
            element = ET.Element("string", {**attributes, "value": image._string(node.value_string_id)})
        elif node.type == 4:
            element = ET.Element("vector", {**attributes, "x": str(node.vector_x), "y": str(node.vector_y)})
        elif node.type == 5:
            element = ET.Element(
                "canvas", {**attributes, "width": str(node.bitmap_width), "height": str(node.bitmap_height)}
            )
        elif node.type == 6:
            element = ET.Element("sound", {**attributes, "length": str(node.audio_length)})
        elif node.type == 7:
            element = ET.Element("uol", {**attributes, "path": image._string(node.value_string_id)})
        elif node.type == 8:
            element = ET.Element("canvas_link", attributes)
        else:
            element = ET.Element("imgdir", attributes)
        if node.child_count:
            group = image, node.children
            if group in self.active:
                return ET.Element("uol", {**attributes, "error": "link_cycle", "reason": "/".join(path)})
            self.active.add(group)
            indices = (
                range(node.children, node.children + node.child_count)
                if children is None
                else sorted(i for key in children if (i := image._find_child(node, key)) is not None)
            )
            for child in indices:
                item = self.element(image, child, path)
                element.append(item)
                if item.tag == "canvas" and self.canvases == "first":
                    break
            self.active.remove(group)
        return element
