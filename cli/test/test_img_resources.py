"""Restricted single-IMG C API contracts using original-format offline fixtures."""

from contextlib import contextmanager
from ctypes import CDLL, POINTER, byref, c_char_p, c_int, c_size_t, c_void_p, create_string_buffer, string_at
from pathlib import Path
import subprocess
import tempfile
import unittest

from beidou_pilot.errors import ClientError
from beidou_pilot.img_resources import ImgDirectory, _NodeInfo
from test.img_fixture import Canvas, Uol, Vector, write_img


class ImgFileContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.temporary = tempfile.TemporaryDirectory(prefix="img-file-contract-")
        cls.addClassCleanup(cls.temporary.cleanup)
        cls.directory = Path(cls.temporary.name)
        root = Path(__file__).resolve().parents[2]
        library = cls.directory / "libbeidou-img.so"
        subprocess.run(
            [
                "g++",
                "-std=c++17",
                "-O2",
                "-fPIC",
                "-shared",
                str(root / "shared/img/ImgResources.cpp"),
                str(root / "shared/img/ImgKeys.cpp"),
                "-o",
                str(library),
            ],
            check=True,
            cwd=cls.directory,
            timeout=90,
        )
        cls.library = CDLL(str(library))
        cls.library.beidou_img_file_open.argtypes = [c_char_p, POINTER(c_void_p), c_char_p, c_size_t]
        cls.library.beidou_img_file_open.restype = c_int
        cls.library.beidou_img_directory_open.argtypes = [c_char_p, c_int, POINTER(c_void_p), c_char_p, c_size_t]
        cls.library.beidou_img_directory_open.restype = c_int
        cls.library.beidou_img_directory_close.argtypes = [c_void_p]
        cls.library.beidou_img_directory_close.restype = None
        cls.library.beidou_img_directory_node.argtypes = [c_void_p, c_size_t, POINTER(_NodeInfo)]
        cls.library.beidou_img_directory_node.restype = c_int
        for name in ("node_count", "source_count"):
            function = getattr(cls.library, "beidou_img_directory_" + name)
            function.argtypes = [c_void_p]
            function.restype = c_size_t
        for name in ("string", "source"):
            function = getattr(cls.library, "beidou_img_directory_" + name)
            function.argtypes = [c_void_p, c_size_t, POINTER(c_size_t)]
            function.restype = c_void_p

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(dir=self.directory)
        self.addCleanup(temporary.cleanup)
        self.data = Path(temporary.name)

    @contextmanager
    def opened(self, path: Path, *, directory: bool = False):
        handle = c_void_p()
        error = create_string_buffer(1024)
        arguments = [str(path).encode(), byref(handle), error, len(error)]
        if directory:
            opened = self.library.beidou_img_directory_open(arguments[0], 0, *arguments[1:])
        else:
            opened = self.library.beidou_img_file_open(*arguments)
        self.assertEqual(1, opened, error.value.decode())
        try:
            yield handle
        finally:
            self.library.beidou_img_directory_close(handle)

    def node(self, handle, index: int) -> _NodeInfo:
        node = _NodeInfo()
        self.assertEqual(1, self.library.beidou_img_directory_node(handle, index, byref(node)))
        return node

    def text(self, handle, index: int, *, source: bool = False) -> str:
        length = c_size_t()
        function = self.library.beidou_img_directory_source if source else self.library.beidou_img_directory_string
        pointer = function(handle, index, byref(length))
        self.assertIsNotNone(pointer)
        return string_at(pointer, length.value).decode()

    def child(self, handle, parent: int, name: str) -> int:
        node = self.node(handle, parent)
        return next(
            index
            for index in range(node.children, node.children + node.child_count)
            if self.text(handle, self.node(handle, index).name_string_id) == name
        )

    def test_single_file_has_image_root_and_only_its_actual_source(self) -> None:
        source = write_img(self.data / "000050000.img", {"info": {"link": 50001}, "x": -45})
        write_img(self.data / "000050001.img", {"x": 999})
        (self.data / "broken.img").write_bytes(b"PKG4")
        with self.opened(source) as handle:
            self.assertEqual("000050000.img", self.text(handle, self.node(handle, 0).name_string_id))
            self.assertEqual(-45, self.node(handle, self.child(handle, 0, "x")).integer)
            self.assertEqual(1, self.library.beidou_img_directory_source_count(handle))
            self.assertEqual(str(source), self.text(handle, 0, source=True))
            for index in range(self.library.beidou_img_directory_node_count(handle)):
                self.assertEqual(0, self.node(handle, index).source_file_id)
        # The directory API still visits the broken sibling and fails, proving
        # that single-file success is not a changed global directory policy.
        handle = c_void_p()
        error = create_string_buffer(1024)
        self.assertEqual(
            0, self.library.beidou_img_directory_open(str(self.data).encode(), 0, byref(handle), error, len(error))
        )
        self.assertIsNone(handle.value)
        self.assertTrue(error.value)

    def test_internal_uol_resolves_but_external_uol_cannot_read_siblings(self) -> None:
        source = write_img(
            self.data / "a.img",
            {
                "target": {"x": 42},
                "alias": Uol("target"),
                "external": Uol("../b.img/target"),
            },
        )
        write_img(self.data / "b.img", {"target": {"x": 888}})
        with self.opened(source) as handle:
            alias = self.child(handle, 0, "alias")
            self.assertEqual(42, self.node(handle, self.child(handle, alias, "x")).integer)
            external = self.node(handle, self.child(handle, 0, "external"))
            self.assertEqual(7, external.type)
            self.assertEqual("../b.img/target", self.text(handle, external.value_string_id))
            self.assertEqual(1, self.library.beidou_img_directory_source_count(handle))

    def test_existing_directory_api_keeps_cross_image_resolution(self) -> None:
        write_img(self.data / "a.img", {"external": Uol("../b.img/target")})
        write_img(self.data / "b.img", {"target": {"x": 888}})
        with self.opened(self.data, directory=True) as handle:
            image = self.child(handle, 0, "a.img")
            target = self.child(handle, image, "external")
            value = self.node(handle, self.child(handle, target, "x"))
            self.assertEqual(888, value.integer)
            self.assertEqual(str(self.data / "b.img"), self.text(handle, value.source_file_id, source=True))
            self.assertEqual(2, self.library.beidou_img_directory_source_count(handle))

    def test_metadata_does_not_follow_canvas_or_reinterpret_ordinary_fields(self) -> None:
        source = write_img(
            self.data / "a.img",
            {
                "info": {"source": 17, "_inlink": "plain text", "_outlink": 0, "copy": Uol("source")},
                "fly": {"0": Canvas(1, 1, {"_outlink": "broken.img/stand/0"})},
            },
        )
        (self.data / "broken.img").write_bytes(b"invalid")
        with self.opened(source) as handle:
            frame = self.node(handle, self.child(handle, self.child(handle, 0, "fly"), "0"))
            self.assertEqual((frame.type, frame.bitmap_width, frame.bitmap_height), (8, 0, 0))
        image = ImgDirectory(source, single_file=True)
        tree, files = image.read_tree((), canvases="none", reference_root=self.data)
        self.assertEqual(files, (source,))
        self.assertEqual(
            {child.get("name"): child.get("value") for child in tree.find("imgdir[@name='info']")},
            {"source": "17", "copy": "17", "_inlink": "plain text", "_outlink": "0"},
        )
        self.assertIsNone(tree.find(".//*[@error]"))
        self.assertIsNone(tree.find(".//canvas"))
        self.assertEqual(image.read_tree(("info", "absent")), (None, ()))
        linked, _ = image.read_tree(("fly", "0"), reference_root=self.data)
        self.assertEqual(linked.get("error"), "invalid_img")

    def test_explicit_geometry_follows_only_the_scoped_chain_and_keeps_local_origin(self) -> None:
        root = self.data / "Mob"
        source = write_img(
            root / "a.img", {"walk": {"0": Canvas(1, 1, {"origin": Vector(152, 266), "source": "Mob/b.img/base"})}}
        )
        write_img(root / "b.img", {"base": Canvas(2, 2, {"_outlink": "_Canvas/c.img/alias"})})
        target = write_img(
            root / "_Canvas/c.img",
            {
                "alias": Uol("frame"),
                "frame": Canvas(3, 3, {"_inlink": "stand/0"}),
                "stand": {"0": Canvas(332, 192, {"origin": Vector(152, 206)})},
            },
        )
        (root / "unrelated.img").write_bytes(b"not an IMG")
        image = ImgDirectory(source, single_file=True)
        restricted, _ = image.read_tree(("walk", "0"))
        self.assertEqual(restricted.get("error"), "out_of_scope")
        frame, files = image.read_tree(("walk", "0"), reference_root=root)
        self.assertEqual((frame.tag, frame.get("width"), frame.get("height")), ("canvas", "332", "192"))
        self.assertEqual(frame.find("vector[@name='origin']").get("y"), "266")
        self.assertEqual(files, (source, target))
        self.assertEqual(image.summary()["sources"], 1)

    def test_missing_invalid_and_cyclic_targets_never_supply_placeholder_dimensions(self) -> None:
        root = self.data / "Mob"
        path = write_img(
            root / "a.img",
            {
                "valid": Canvas(8, 6, {}),
                "same": Canvas(1, 1, {"source": "Mob/a.img/valid"}),
                "bad": Canvas(1, 1, {"source": 3}),
                "value": 1,
                "scalar": Canvas(1, 1, {"_inlink": "value"}),
                "missing": Canvas(1, 1, {"_inlink": "absent"}),
                "self": Canvas(1, 1, {"_inlink": "self"}),
                "chain": Canvas(1, 1, {"_outlink": "b.img/next"}),
                "outside": Canvas(1, 1, {"_outlink": "../other.img/frame"}),
                "alias": Canvas(1, 1, {"source": "redirect.img/frame"}),
                "late": Canvas(1, 1, {"source": "late.img/frame"}),
            },
        )
        write_img(root / "b.img", {"next": Canvas(1, 1, {"source": "a.img/chain"})})
        outside = write_img(self.data / "other.img", {"frame": Canvas(20, 30, {})})
        (root / "redirect.img").symlink_to(outside)
        image = ImgDirectory(path, single_file=True)
        tree, _ = image.read_tree((), reference_root=root)
        for name, kind in {
            "bad": "invalid_link",
            "scalar": "not_canvas",
            "missing": "missing_node",
            "self": "link_cycle",
            "chain": "link_cycle",
            "outside": "out_of_scope",
            "alias": "out_of_scope",
            "late": "missing_file",
        }.items():
            with self.subTest(name=name):
                frame = tree.find(f"./*[@name='{name}']")
                self.assertEqual((frame.tag, frame.get("error")), ("canvas_link", kind))
                self.assertNotIn("width", frame.attrib)
                self.assertTrue(frame.get("reason"))
        self.assertEqual(tree.find("canvas[@name='same']").get("width"), "8")
        write_img(root / "late.img", {"frame": Canvas(60, 70, {})})
        frame, _ = image.read_tree(("late",), reference_root=root)
        self.assertEqual(frame.get("height"), "70")

    def test_external_alias_can_be_an_intermediate_directory(self) -> None:
        root = self.data / "Npc"
        source = write_img(
            root / "a.img",
            {
                "stand": Uol("../b.img/idle"),
                "mirror": Canvas(1, 1, {"source": "Npc/a.img/stand/0", "origin": Vector(9, 8)}),
            },
        )
        target = write_img(root / "b.img", {"idle": {"0": Canvas(44, 60, {"origin": Vector(22, 50)})}})
        image = ImgDirectory(source, single_file=True)
        for path, origin in ((("stand", "0"), "22"), (("mirror",), "9")):
            with self.subTest(path=path):
                frame, files = image.read_tree(path, reference_root=root)
                self.assertEqual(files, (source, target))
                self.assertEqual((frame.tag, frame.get("name"), frame.get("width")), ("canvas", path[-1], "44"))
                self.assertEqual(frame.find("vector").get("x"), origin)

    def test_invalid_dimensions_do_not_poison_properties_or_propagate_to_an_alias(self) -> None:
        for size in (-1, 0, 65537):
            with self.subTest(size=size):
                path = write_img(
                    self.data / "a.img",
                    {
                        "level": 14,
                        "bad": Canvas(size, 17, {}),
                        "linked": Canvas(1, 1, {"_inlink": "bad"}),
                    },
                )
                tree, _ = ImgDirectory(path, single_file=True).read_tree(())
                self.assertEqual(tree.find("long").get("value"), "14")
                self.assertEqual(len(tree.findall("./*[@error='invalid_dimensions']")), 2)
                self.assertIsNone(tree.find("canvas"))

    def test_file_failures_are_classified_and_truncation_is_not_read_as_zero(self) -> None:
        valid = write_img(self.data / "truncated.img", {"info": {"undead": 1}})
        valid.write_bytes(valid.read_bytes()[:-1])
        unsupported = write_img(self.data / "unsupported.img", {"number": 5})
        unsupported.write_bytes(unsupported.read_bytes()[:-2] + b"\x7e\x05")
        for path, kind in (
            (valid, "invalid_img"),
            (unsupported, "unsupported_img"),
            (self.data / "absent.img", "missing_file"),
        ):
            with self.subTest(path=path), self.assertRaises(ClientError) as raised:
                ImgDirectory(path, single_file=True)
            self.assertEqual(raised.exception.code, "metadata_unreadable")
            self.assertEqual(raised.exception.details["kind"], kind)
            self.assertIn(path.name, raised.exception.details["reason"])

    def test_missing_empty_wrong_kind_and_invalid_img_fail_explicitly(self) -> None:
        empty = self.data / "empty.img"
        empty.write_bytes(b"")
        invalid = self.data / "invalid.img"
        invalid.write_bytes(b"PKG4")
        other = write_img(self.data / "other.bin", {"x": 1})
        for source in (self.data / "missing.img", self.data, empty, invalid, other):
            with self.subTest(source=source.name):
                handle = c_void_p()
                error = create_string_buffer(1024)
                self.assertEqual(
                    0, self.library.beidou_img_file_open(str(source).encode(), byref(handle), error, len(error))
                )
                self.assertIsNone(handle.value)
                self.assertTrue(error.value)


if __name__ == "__main__":
    unittest.main()
