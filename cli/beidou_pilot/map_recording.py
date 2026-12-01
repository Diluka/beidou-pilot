"""Record one observed GUI scene without taking input ownership."""

from datetime import datetime, timezone
from decimal import Decimal
import json
import math
import os
import re
import time
from typing import TypedDict, cast

from .backend import Backend
from .bridge import BridgeClient, BridgeSnapshot
from .catalog import Catalog
from .errors import ClientError, JsonObject, JsonValue
from .observations import NativeObserver


SCHEMA = "beidou-map-recording/v1"
ATTACK_POLL_SECONDS = 0.25
ATTACK_TIMEOUT_SECONDS = 0.15
FRAME_READ_RETRY = frozenset({"stale_bridge_state", "bridge_unavailable"})
ATTACK_READ_RETRY = frozenset({"native_observation_not_ready", "native_observation_busy", "native_observation_timeout"})
SCOPE_CHANGED = frozenset(
    {
        "instance_changed",
        "character_changed",
        "scene_changed",
        "bridge_session_mismatch",
        "container_identity_changed",
        "remote_attacks_identity_changed",
    }
)


class AttackBatch(TypedDict):
    source: str
    map_id: int
    first_seq: int
    last_seq: int
    events: list[JsonObject]


def _check_frame(initial: BridgeSnapshot, current: BridgeSnapshot) -> None:
    if (current["instance_id"], current["run_id"]) != (initial["instance_id"], initial["run_id"]):
        raise ClientError("instance_changed", "旁观客户端身份已变化，未接续新实例。")
    if (current["scene_generation"], current["map_id"]) != (initial["scene_generation"], initial["map_id"]):
        raise ClientError("scene_changed", "旁观场景已变化，未接续新场景。")
    character = current["character"]
    if character is not None and character["id"] != cast(JsonObject, initial["character"])["id"]:
        raise ClientError("character_changed", "旁观角色已变化，未接续新角色。")


def _attack_batch(report: JsonObject, initial: BridgeSnapshot, after: int) -> AttackBatch:
    if (report["instance_id"], report["run_id"]) != (initial["instance_id"], initial["run_id"]):
        raise ClientError("instance_changed", "攻击观察不属于当前旁观客户端。")
    data = cast(AttackBatch, report["data"])
    if (report["scene_generation"], data["map_id"]) != (initial["scene_generation"], initial["map_id"]):
        raise ClientError("scene_changed", "攻击观察不属于当前旁观场景。")
    first, last = data["first_seq"], data["last_seq"]
    if not (1 <= first <= last + 1 and 0 <= after <= last):
        raise ClientError("remote_attack_sequence_invalid", "攻击观察的保留序号或游标无效。")
    return data


def record_map(backend: Backend, name: str, *, character_id: int, seconds: float, interval_ms: int) -> JsonObject:
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", name):
        raise ClientError("invalid_record_map_options", "录制名须为1至64位字母、数字、短横线或下划线。")
    if not (1 <= character_id <= 0x7FFFFFFF and 0.1 <= seconds <= 600 and 25 <= interval_ms <= 1000):
        raise ClientError(
            "invalid_record_map_options", "目标角色 ID 须为正 int32，录制 0.1 至 600 秒，间隔 25 至 1000 毫秒。"
        )

    directory = backend.root / "captures"
    path = directory / f"map-{name}.jsonl"
    if directory.is_symlink():
        raise ClientError("record_map_path_unavailable", "录制目录不能是符号链接。", {"path": str(path)})
    if path.exists():
        raise ClientError("record_map_exists", "录制文件已存在，拒绝覆盖。", {"path": str(path)})

    bridge = BridgeClient(backend.root, backend.name, backend.instance)
    initial = bridge.snapshot()
    character, map_id = initial["character"], initial["map_id"]
    if not initial["ready"] or character is None or map_id is None:
        raise ClientError("record_map_not_ready", "录制需要已经入图的独立旁观角色。")
    if character["id"] == character_id:
        raise ClientError("record_map_self_target", "目标角色不能与旁观角色相同。")
    geometry = Catalog(backend.root).map(map_id)
    current = bridge.snapshot()
    _check_frame(initial, current)
    if not current["ready"]:
        raise ClientError("record_map_not_ready", "静态资料载入后，旁观角色未取得已入图的有效状态。")
    observer = NativeObserver(backend.root, backend.name, backend.instance)
    baseline_report = observer.remote_attacks(0)
    baseline = _attack_batch(baseline_report, initial, 0)
    baseline_seq = baseline["last_seq"]
    attack_cursor = baseline_seq
    # The stream begins at the verified request boundary, after the potentially slow static lookup.
    start_seq = cast(int, baseline_report["seq"])
    started_at_ms = cast(int, baseline_report["observed_at_ms"])
    duration_ms = Decimal(str(seconds)) * 1000
    ends_before_ms = started_at_ms + math.ceil(duration_ms)
    slots = math.ceil(duration_ms / interval_ms)
    started = time.monotonic()
    deadline = started + seconds
    period = interval_ms / 1000
    next_slot = 0
    next_attack = started + min(ATTACK_POLL_SECONDS, period)
    attack_observed_at_ms = started_at_ms
    last_frame_seq: int | None = None
    frames = attacks = gaps = 0
    status, reason = "completed", "duration_elapsed"
    failure: ClientError | None = None

    try:
        directory.mkdir(mode=0o700, exist_ok=True)
        descriptor = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError as error:
        raise ClientError("record_map_exists", "录制文件已存在，拒绝覆盖。", {"path": str(path)}) from error
    except OSError as error:
        raise ClientError(
            "record_map_path_unavailable", "无法创建私密录制文件。", {"path": str(path), "reason": str(error)}
        ) from error

    with os.fdopen(descriptor, "w", encoding="utf-8", buffering=1) as output:

        def append(kind: str, **fields: JsonValue) -> None:
            output.write(json.dumps({"kind": kind, **fields}, ensure_ascii=False, separators=(",", ":")) + "\n")

        def elapsed_ms() -> int:
            return round((time.monotonic() - started) * 1000)

        def gap(stream: str, reason: str, **fields: JsonValue) -> None:
            nonlocal gaps
            append("gap", stream=stream, reason=reason, elapsed_ms=elapsed_ms(), **fields)
            gaps += 1

        def poll_attacks(timeout: float) -> None:
            nonlocal attack_cursor, attacks, attack_observed_at_ms
            try:
                report = observer.remote_attacks(attack_cursor, timeout=timeout)
            except ClientError as error:
                if error.code not in ATTACK_READ_RETRY:
                    raise
                gap("remote_attack", "observation_deferred", after_seq=attack_cursor, error_code=error.code)
                return
            data = _attack_batch(report, initial, attack_cursor)
            first, last = data["first_seq"], data["last_seq"]
            expected = max(first, attack_cursor + 1)
            events = data["events"]
            if len(events) != last + 1 - expected or any(
                (event["seq"], event["scene_generation"], event["map_id"]) != (seq, initial["scene_generation"], map_id)
                for seq, event in enumerate(events, expected)
            ):
                raise ClientError("remote_attack_sequence_invalid", "攻击观察的事件与保留区间或旁观场景不一致。")
            if first > attack_cursor + 1:
                gap("remote_attack", "native_retention_overrun", first_seq=attack_cursor + 1, last_seq=first - 1)
            for event in events:
                if started_at_ms <= cast(int, event["observed_at_ms"]) < ends_before_ms:
                    append("remote_attack", data=event)
                    attacks += 1
            attack_cursor = last
            attack_observed_at_ms = cast(int, report["observed_at_ms"])

        try:
            append(
                "header",
                schema=SCHEMA,
                source="client-native-state",
                readonly=True,
                instance_id=initial["instance_id"],
                run_id=initial["run_id"],
                scene_generation=initial["scene_generation"],
                map_id=map_id,
                observer_character_id=character["id"],
                target_character_id=character_id,
                seconds=seconds,
                interval_ms=interval_ms,
                start_seq=start_seq,
                started_at_ms=started_at_ms,
                ends_before_ms=ends_before_ms,
                started_at=datetime.fromtimestamp(started_at_ms / 1000, timezone.utc).isoformat(),
                attack_source=baseline["source"],
                attack_baseline_seq=baseline_seq,
            )
            append("map", map_id=map_id, data=geometry)
            while (now := time.monotonic()) < deadline:
                scheduled = started + next_slot * period
                if next_slot < slots and now >= scheduled:
                    slot = min(slots - 1, max(next_slot, int((now - started) / period)))
                    if slot > next_slot:
                        gap("frame", "schedule_overrun", first_slot=next_slot, last_slot=slot - 1)
                    next_slot = slot + 1
                    try:
                        state = bridge.snapshot()
                    except ClientError as error:
                        if error.code not in FRAME_READ_RETRY:
                            raise
                        gap(
                            "frame", "bridge_sample_unavailable", first_slot=slot, last_slot=slot, error_code=error.code
                        )
                    else:
                        _check_frame(initial, state)
                        seq = state["seq"]
                        observed_at_ms = state["observed_at_ms"]
                        if last_frame_seq is not None and seq < last_frame_seq:
                            raise ClientError("frame_sequence_regressed", "旁观帧的原生序号倒退。")
                        why = None
                        if not state["ready"]:
                            why = "scene_unready"
                        elif seq < start_seq or observed_at_ms < started_at_ms:
                            why = "frame_before_baseline"
                        elif observed_at_ms >= ends_before_ms:
                            why = "frame_at_or_after_deadline"
                        elif seq == last_frame_seq:
                            why = "duplicate_bridge_sample"
                        if why == "frame_before_baseline" and slot == 0:
                            # The baseline response can arrive before the next scheduled state publication.
                            remaining = min(started + period, next_attack, deadline) - time.monotonic()
                            if remaining > 0:
                                next_slot = 0
                                time.sleep(min(0.01, remaining))
                                continue
                        if why is not None:
                            gap("frame", why, first_slot=slot, last_slot=slot, seq=seq)
                        else:
                            native = cast(JsonObject, state)
                            keys = (
                                "position",
                                "facing",
                                "players",
                                "players_complete",
                                "monsters",
                                "monsters_complete",
                                "drops",
                                "drops_complete",
                                "npcs",
                                "projectiles",
                                "projectiles_complete",
                            )
                            fields = {key: native.get(key) for key in keys}
                            players = cast(list[JsonObject] | None, fields["players"])
                            target_present = None
                            if players is not None:
                                if any(row.get("character_id") == character_id for row in players):
                                    target_present = True
                                elif fields["players_complete"] is True:
                                    target_present = False
                            append(
                                "frame",
                                slot=slot,
                                elapsed_ms=elapsed_ms(),
                                seq=seq,
                                observed_at_ms=observed_at_ms,
                                target_present=target_present,
                                npcs_complete=(fields["npcs"] is not None) if "npcs" in native else None,
                                **fields,
                            )
                            frames += 1
                            last_frame_seq = seq
                now = time.monotonic()
                if next_attack <= now < deadline:
                    poll_attacks(min(ATTACK_TIMEOUT_SECONDS, deadline - now))
                    # Do not queue catch-up requests or occupy the observation domain for every frame.
                    next_attack = time.monotonic() + ATTACK_POLL_SECONDS
                else:
                    next_frame = started + next_slot * period if next_slot < slots else deadline
                    wake = min(next_frame, next_attack, deadline)
                    time.sleep(max(0.0, wake - now))
            if next_slot < slots:
                gap("frame", "schedule_overrun", first_slot=next_slot, last_slot=slots - 1)
            # Drain through the final verified native response; a delayed final read is marked as such.
            poll_attacks(ATTACK_TIMEOUT_SECONDS)
            if frames == 0:
                status, reason = "failed", "no_frames"
        except KeyboardInterrupt:
            status, reason = "cancelled", "interrupted"
        except ClientError as error:
            failure = error
            reason = error.code
            status = "stopped" if reason in SCOPE_CHANGED else "failed"
        except OSError as error:
            raise ClientError(
                "record_map_write_failed",
                "无法继续写入录制文件，保留已写内容。",
                {"path": str(path), "reason": str(error)},
            ) from error

        try:
            if attack_observed_at_ms < ends_before_ms:
                gap(
                    "remote_attack",
                    "recording_ended_before_drain",
                    after_seq=attack_cursor,
                    last_confirmed_at_ms=attack_observed_at_ms,
                )
            summary: JsonObject = {
                "schema": SCHEMA,
                "status": status,
                "reason": reason,
                "elapsed_ms": elapsed_ms(),
                "frames": frames,
                "remote_attacks": attacks,
                "gaps": gaps,
                "attack_last_seq": attack_cursor,
                "attack_observed_at_ms": attack_observed_at_ms,
            }
            if failure is not None:
                summary["error"] = {"code": failure.code, "message": failure.message, "details": failure.details}
            append("end", **summary)
        except OSError as error:
            raise ClientError(
                "record_map_write_failed", "无法写入结束记录，保留已写内容。", {"path": str(path), "reason": str(error)}
            ) from error
    return {**summary, "path": str(path), "readonly": True}
