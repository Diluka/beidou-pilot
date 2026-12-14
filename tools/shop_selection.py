"""Use the generated catalogue to discover candidates, not to authorize a trade."""

from collections.abc import Iterator
from typing import NamedTuple


class Shop(NamedTuple):
    shop_id: int
    npc_id: int
    name: str | None
    map_id: int
    point: tuple[int, int] | None
    items: frozenset[int] | None
    entry: str
    buys: dict

    def accepts(self, inventory_types: set[int]) -> bool:
        known = self.buys["inventory_types"]
        return (
            self.entry == "ordinary"
            and self.buys["status"] == "yes"
            and known is not None
            and inventory_types.issubset(known)
        )


def shops_at(index: dict) -> Iterator[Shop]:
    by_location: dict[tuple[int, int], list[Shop]] = {}
    for record in index["records"]:
        source = record["shop"]
        if source["npc_id"] is None:
            continue
        locations: dict[int, list[tuple[int, int]]] = {}
        for placement in record["placements"]:
            locations.setdefault(placement["map_id"], []).append((placement["x"], placement["y"]))
        for map_id, points in sorted(locations.items()):
            ids = source["item_ids"]
            shop = Shop(
                source["shop_id"],
                source["npc_id"],
                source.get("npc_name"),
                map_id,
                points[0] if len(points) == 1 else None,
                frozenset(ids) if ids is not None else None,
                source["entry"] if len(points) == 1 else "unknown",
                source["buys"],
            )
            by_location.setdefault((map_id, shop.npc_id), []).append(shop)
    for records in by_location.values():
        # The executor opens by exact NPC template. Several indexed shop IDs may
        # nevertheless refer to that template; no single one is selectable.
        yield from records if len(records) == 1 else (shop._replace(entry="unknown") for shop in records)
