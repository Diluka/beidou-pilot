"""Single-host, optional Hunt partitions. No controller, game or mailbox access."""

import argparse
from collections import Counter, defaultdict
from contextlib import contextmanager
from dataclasses import dataclass, field
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
from tempfile import NamedTemporaryFile
import time
from typing import NamedTuple

POLL, FRESH, LEASE, MARGIN = 500, 2500, 8000, 1500


def replace(path, text):
    with NamedTemporaryFile("w", dir=path.parent, encoding="utf-8", delete_on_close=False) as stream:
        stream.write(text)
        stream.close()
        os.replace(stream.name, path)


def read_json(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except ValueError as error:
        raise OSError(f"无效持久化数据: {path}") from error
    if not isinstance(data, dict):
        raise OSError(f"无效持久化数据: {path}")
    return data


class Identity(NamedTuple):
    session_id: str
    character_id: int
    request_id: str
    goal_id: str
    map_id: int
    scene_generation: int
    party_id: int
    party_generation: int


class Band(NamedTuple):
    x_min: int
    x_max: int
    x_max_inclusive: bool
    assist_px: int


EMPTY = Band(0, 0, False, 0)


def bands(left: int, right: int, n: int) -> list[Band]:
    width = right - left
    if not 2 <= n <= 6 or width < n:
        return []
    cuts = [left + width * i // n for i in range(n + 1)]
    return [Band(a, b, b == right, min(20, width // (2 * n))) for a, b in zip(cuts, cuts[1:])]


@dataclass
class Sample:
    session: str
    seq: int
    stamp: int
    reason: str | None
    applied: dict | None
    identity: Identity | None = None
    bounds: tuple[int, int] | None = None
    peers: Counter[int] | None = None
    roster: set[int] | None = None


def number(value):
    return type(value) in (float, int) and math.isfinite(value)


def observe(folder, previous, now):
    # Take mtime from the open snapshot, not the next file to replace it.
    try:
        with (folder / "state.json").open(encoding="utf-8") as stream:
            stamp = os.fstat(stream.fileno()).st_mtime_ns // 1_000_000
            state = json.load(stream)
    except (OSError, ValueError):
        return previous
    if not isinstance(state, dict) or stamp > now:
        return previous
    c = state.get("coordination")
    session = state.get("session_id")
    if state.get("mode") != "agent" or not isinstance(c, dict) or type(c.get("schema")) is not int or c["schema"] != 2:
        return Sample(session, 0, stamp, "unsupported", None)
    seq = c.get("sample_seq")
    if type(seq) is not int or seq < 1 or (previous and previous.session == session and previous.seq >= seq):
        return previous
    ack = c.get("applied")
    sample = Sample(session, seq, stamp, None, ack if isinstance(ack, dict) else None)
    if c.get("policy") != "auto":
        sample.reason = "disabled"
    elif c.get("eligible") is not True:
        sample.reason = c.get("reason") or "not_hunting"
    else:
        who = Identity(
            session,
            c.get("character_id"),
            c.get("request_id"),
            c.get("goal_id"),
            state.get("map_id"),
            state.get("scene_generation"),
            c.get("party_id"),
            c.get("party_generation"),
        )
        roster = c.get("party_member_ids")
        if (
            c.get("party_status") != "joined"
            or not all(type(i) is int and i > 0 for i in (who.party_id, who.party_generation, who.character_id))
            or not isinstance(roster, list)
            or not 1 <= len(roster) <= 6
            or not all(type(i) is int and i > 0 for i in roster)
            or len(set(roster)) != len(roster)
            or who.character_id not in roster
        ):
            sample.reason = "party_unknown"
            return sample
        left, right = c.get("terrain_left"), c.get("terrain_right")
        if (
            not all(
                isinstance(s, str) and re.fullmatch(r"[^\s=\x00]+", s) for s in (session, who.request_id, who.goal_id)
            )
            or not all(type(i) is int and i >= 0 for i in (who.map_id, who.scene_generation))
            or who.scene_generation == 0
            or not all(number(v) for v in (state.get("x"), state.get("y"), left, right))
        ):
            return previous
        sample.identity = who
        sample.roster = set(roster)
        sample.bounds = math.floor(left), math.ceil(right)
        visible = c.get("visible_ids")
        if c.get("players_complete") is True and isinstance(visible, list) and all(type(i) is int for i in visible):
            sample.peers = Counter(visible)
    return sample


def grouping(members):
    if not 2 <= len(members) <= 6:
        return {}, "member_count"
    if len({s.bounds for s in members.values()}) != 1:
        return {}, "bounds_conflict"
    ids = {s.identity.character_id for s in members.values()}
    if len(ids) != len(members) or any(not ids <= s.roster for s in members.values()):
        return {}, "party_unconfirmed"
    if any(
        s.peers is not None and any(s.peers[i] != 1 for i in ids - {s.identity.character_id}) for s in members.values()
    ):
        return {}, "peer_unconfirmed"
    if any(s.peers is None for s in members.values()):
        return {}, "incomplete"
    ranges = bands(*next(iter(members.values())).bounds, len(members))
    ordered = sorted(members, key=lambda b: members[b].identity.character_id)
    return dict(zip(ordered, ranges)), None if ranges else "empty_band"


def matches(ack, sent):
    return (
        ack
        and sent
        and all(
            type(ack.get(k)) is type(value) and ack[k] == value
            for k, value in sent.items()
            if k not in ("bot_id", "schema", "issued_ms")
        )
    )


@dataclass
class Plan:
    generation: int
    identities: dict[str, Identity]
    ranges: dict[str, Band]
    since: int
    last_seen: int = 0
    phase: str = "attaching"
    sent: dict[str, dict] = field(default_factory=dict)
    confirmed: dict[str, dict] = field(default_factory=dict)
    results: dict[str, str] = field(default_factory=dict)
    renewals: int = 0

    @property
    def key(self):
        return hashlib.sha256(json.dumps(self.identities).encode()).hexdigest()

    def waiting(self):
        return {bot: msg["revision"] for bot, msg in self.sent.items() if self.confirmed.get(bot) != msg}


class Fleet:
    def __init__(self, root: Path, environment: str):
        self.workbenches = root / "private/workbenches" / environment
        self.directory = root / "private/botfleet" / environment
        if self.directory.resolve() != self.directory:
            raise OSError(f"不允许链接: {self.directory}")
        for name in (".lock", "service-state.json", "events.jsonl", "attach-state.json"):
            if (self.directory / name).is_symlink():
                raise OSError(f"不允许链接: {self.directory / name}")
        self.epoch = secrets.token_hex(16)
        self.generation = 0
        self.revisions = Counter()
        self.folders: dict[str, Path] = {}
        self.samples: dict[str, Sample] = {}
        self.plans: dict[str, Plan] = {}
        self.probes = {}
        self.draining = {}
        self.failures = {}
        self.history = self.directory / "attach-state.json"
        self.events = self.directory / "events.jsonl"

    @contextmanager
    def locked(self):
        self.directory.mkdir(parents=True, exist_ok=True)
        with (self.directory / ".lock").open("a") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            yield

    def discover(self, filename):
        if self.workbenches.resolve() != self.workbenches:
            raise OSError(f"不允许链接: {self.workbenches}")
        try:
            entries = sorted(self.workbenches.iterdir())
        except FileNotFoundError:
            return
        for entry in entries:
            folder = entry / "bot"
            if (
                re.fullmatch(r"[^\W_][\w.-]*", entry.name)
                and not entry.is_symlink()
                and not folder.is_symlink()
                and not (folder / "coord.conf").is_symlink()
                and (folder / filename).is_file(follow_symlinks=False)
            ):
                yield f"{self.workbenches.name}/{entry.name}", folder

    def start(self, now, retry=False):
        self.failures = {} if retry else read_json(self.history)
        if any(
            not re.fullmatch("[a-f0-9]{64}", key)
            or not isinstance(v, list)
            or len(v) != 2
            or not all(type(i) is int for i in v)
            or not 1 <= v[0] <= 3
            for key, v in self.failures.items()
        ):
            raise OSError("无效的认领失败记录")
        replace(self.history, json.dumps(self.failures))
        # A previous epoch may have died between two writes. Never adopt its acknowledgements.
        self.scan(now)
        for bot, folder in self.discover("coord.conf"):
            try:
                lines = (folder / "coord.conf").read_text(encoding="utf-8").splitlines()
                old = dict(line.split("=", 1) for line in lines)
                if old.get("schema") != "2" or old.get("bot_id") != bot:
                    continue
                for key in (
                    "revision",
                    "generation",
                    "issued_ms",
                    "lease_until_ms",
                    "character_id",
                    "map_id",
                    "scene_generation",
                    "party_id",
                    "party_generation",
                ):
                    old[key] = int(old[key])
                if (
                    not old.get("participants")
                    or not 0 < old["lease_until_ms"] - old["issued_ms"] <= LEASE
                    or old["lease_until_ms"] > now + LEASE
                ):
                    raise ValueError("invalid residual")
            except FileNotFoundError:
                continue
            except (KeyError, ValueError):
                self.draining[bot] = {"lease_until_ms": now + LEASE}
                continue
            if old["lease_until_ms"] > now:
                sample = self.samples.get(bot)
                if not sample or now - sample.stamp > FRESH or not sample.identity:
                    self.draining[bot] = old
                elif any(old.get(k) != v for k, v in sample.identity._asdict().items()):
                    continue
                elif old.get("phase") == "release":
                    self.draining[bot] = old | EMPTY._asdict()
                else:
                    self.release(bot, old, now)

    def write(self, bot, msg):
        folder = self.folders[bot]
        if folder.resolve() != folder:
            raise OSError(f"不允许链接: {folder}")
        replace(
            folder / "coord.conf",
            "".join(f"{k}={int(v) if type(v) is bool else v}\n" for k, v in msg.items()),
        )

    def release(self, bot, msg, now):
        if msg["lease_until_ms"] <= now:
            return
        # Leaving a party closes the local assignment before our next poll. The manager will
        # not accept a new release for the old party. Only trust its exact terminal receipt.
        sample = self.samples.get(bot)
        if sample and sample.session == msg["session_id"] and now - sample.stamp <= FRESH:
            ack = sample.applied
            if matches(ack, msg) and ack.get("result") == "rejected" and ack.get("reason") == "identity_changed":
                return
        release = dict(msg, **EMPTY._asdict(), phase="release", issued_ms=now, revision=msg["revision"] + 1)
        self.draining[bot] = release
        if not sample or sample.session != msg["session_id"]:
            return
        try:
            self.write(bot, release)
        except OSError as error:
            print(f"{bot}: release write_failed: {error}", file=sys.stderr)

    def publish(self, plan, phase, now):
        participants = ",".join(str(plan.identities[b].character_id) for b in plan.ranges)
        for bot, identity in plan.identities.items():
            self.revisions[bot] += 1
            band = plan.ranges[bot] if phase == "active" else EMPTY
            msg = dict(
                schema=2,
                participants=participants,
                bot_id=bot,
                **identity._asdict(),
                epoch=self.epoch,
                generation=plan.generation,
                revision=self.revisions[bot],
                phase=phase,
                issued_ms=now,
                lease_until_ms=now + LEASE,
                **band._asdict(),
            )
            try:
                self.write(bot, msg)
            except OSError as error:
                self.event(now, plan, "write_failed", bot=bot, revision=msg["revision"], error=str(error))
                return "write_failed"
            plan.sent[bot] = msg

    def event(self, now, plan, event, **details):
        identity = next(iter(plan.identities.values()))
        record = dict(
            time_ms=now,
            epoch=self.epoch,
            generation=plan.generation,
            party_id=identity.party_id,
            map_id=identity.map_id,
            event=event,
            **details,
        )
        if self.events.exists() and self.events.stat().st_size >= 1024 * 1024:
            self.events.replace(self.events.with_suffix(".jsonl.1"))
        with self.events.open("a", encoding="utf-8") as stream:
            print(json.dumps(record), file=stream)

    def detach(self, group, now, reason):
        plan = self.plans.pop(group)
        for bot, msg in plan.sent.items():
            self.revisions[bot] += 1
            self.release(bot, msg, now)
        self.event(
            now, plan, "detaching", reason=reason, phase=plan.phase, waiting=plan.waiting(), renewals=plan.renewals
        )
        if reason not in ("shutdown", "identity_changed", "members_changed", "local_override", "safety_exit"):
            count = min(3, self.failures.get(plan.key, [0])[0] + 1)
            self.failures[plan.key] = [count, now + 10000 * 2 ** (count - 1)]
            replace(self.history, json.dumps(self.failures))

    def advance(self, plan, now):
        if plan.phase in ("attaching", "activating") and now - plan.since > FRESH:
            return "hold_timeout" if plan.phase == "attaching" else "activation_timeout"
        if plan.phase == "positioning" and now - plan.since >= 30000:
            return "band_unreachable"
        if any(m["lease_until_ms"] <= now + MARGIN for m in plan.confirmed.values()):
            return "lease_expired"
        for bot, msg in plan.sent.items():
            ack = self.samples[bot].applied
            current = matches(ack, msg)
            confirmed = plan.confirmed.get(bot)
            if not current and not matches(ack, confirmed):
                # A newer observation withdrew a previously confirmed assignment.
                # Before the first active ack, the client may already have dropped its hold ack.
                if confirmed == msg or plan.phase in ("steady", "positioning"):
                    return "unconfirmed"
                continue
            result = ack.get("result")
            if result in ("expired", "rejected", "released"):
                return ack.get("reason") or result
            if not current and confirmed["phase"] != msg["phase"]:
                continue
            if result not in (("hold",) if msg["phase"] == "hold" else ("positioning", "active")):
                return "unconfirmed"
            if current and confirmed != msg:
                if not plan.renewals:
                    self.event(
                        now,
                        plan,
                        "ack",
                        bot=bot,
                        revision=msg["revision"],
                        result=result,
                        latency_ms=now - msg["issued_ms"],
                    )
                plan.confirmed[bot] = msg
            plan.results[bot] = result
        if plan.phase in ("attaching", "activating") and plan.waiting():
            return
        if plan.phase == "attaching":
            if any(m["lease_until_ms"] < now + FRESH + 1000 for m in plan.confirmed.values()):
                return "hold_timeout"
            plan.phase, plan.since = "activating", now
            self.event(now, plan, plan.phase)
            return self.publish(plan, "active", now)
        phase = "steady" if all(r == "active" for r in plan.results.values()) else "positioning"
        if phase != plan.phase:
            plan.phase, plan.since = phase, now
            self.event(now, plan, phase)
            if phase == "steady" and self.failures.pop(plan.key, None):
                replace(self.history, json.dumps(self.failures))
        if not plan.waiting() and min(m["lease_until_ms"] for m in plan.confirmed.values()) <= now + LEASE // 2:
            plan.renewals += 1
            return self.publish(plan, "active", now)

    def scan(self, now):
        groups = defaultdict(dict)
        bots = {}
        self.folders = dict(self.discover("state.json"))
        for bot in self.samples.keys() - self.folders.keys():
            del self.samples[bot]
        for bot, path in self.folders.items():
            sample = observe(path, self.samples.get(bot), now)
            if sample:
                self.samples[bot] = sample
            age = now - sample.stamp if sample else None
            reason = sample.reason if sample and age <= FRESH else "observation_stale"
            bots[bot] = dict(age_ms=age, reason=reason, applied=sample.applied if sample else None)
            if not reason:
                groups[f"{sample.identity.party_id}:{sample.identity.map_id}"][bot] = sample
                bots[bot].update(sample.identity._asdict(), sample_seq=sample.seq)
        return groups, bots

    def tick(self, now, *, preview=False):
        groups, bots = self.scan(now)
        for bot, msg in list(self.draining.items()):
            s = self.samples.get(bot)
            if now >= msg["lease_until_ms"] or (
                s
                and now - s.stamp <= FRESH
                and (
                    (s.identity and any(msg[k] != v for k, v in s.identity._asdict().items() if k in msg))
                    or (
                        msg.get("phase") == "release"
                        and matches(s.applied, msg)
                        and s.applied.get("result") == "released"
                    )
                )
            ):
                del self.draining[bot]
        # Even after all responsive members released, an absent member may still own its old band.
        draining_groups = {f"{msg['party_id']}:{msg['map_id']}" for msg in self.draining.values() if "map_id" in msg}
        details = {}
        for group in sorted(groups.keys() | self.plans.keys() | self.probes.keys() | draining_groups):
            members = groups[group]
            identities = {b: s.identity for b, s in members.items()}
            ranges, reason = grouping(members)
            info = details[group] = dict(
                phase="standby",
                candidates=list(members),
                reason=reason,
                ranges={b: band._asdict() for b, band in ranges.items()},
            )
            if preview:
                continue
            plan = self.plans.get(group)
            if plan:
                if identities != plan.identities:
                    reason = next(
                        (bots[b]["reason"] for b in plan.identities if b in bots and bots[b]["reason"]),
                        "identity_changed" if identities.keys() == plan.identities.keys() else "members_changed",
                    )
                elif reason == "incomplete":
                    if now - plan.last_seen <= FRESH:
                        reason = None
                    else:
                        reason = "observation_stale"
                elif not reason and ranges != plan.ranges:
                    reason = "bounds_conflict"
                elif not reason:
                    plan.last_seen = min(s.stamp for s in members.values())
                if not reason:
                    reason = self.advance(plan, now)
            elif group in draining_groups or any(
                b in self.draining or any(b in p.identities for p in self.plans.values()) for b in members
            ):
                self.probes.pop(group, None)
                info.update(phase="detaching", reason="previous_lease")
                continue
            elif reason:
                self.probes.pop(group, None)
                continue
            else:
                plan = Plan(self.generation + 1, identities, ranges, now)
                count, retry = self.failures.get(plan.key, [0, 0])
                if count == 3 or retry > now:
                    info.update(
                        reason="paused" if count == 3 else "backoff",
                        failures=count,
                        retry_ms=None if count == 3 else retry,
                    )
                    continue
                previous = self.probes.get(group)
                if not previous or previous[:2] != (identities, ranges):
                    self.probes[group] = identities, ranges, members
                    info.update(reason="stabilizing")
                    continue
                if any(
                    s.stamp - previous[2][b].stamp < 1000 or s.seq <= previous[2][b].seq for b, s in members.items()
                ):
                    info.update(reason="stabilizing")
                    continue
                del self.probes[group]
                self.generation += 1
                plan.last_seen = min(s.stamp for s in members.values())
                self.plans[group] = plan
                self.event(now, plan, "attaching", members=identities, ranges=info["ranges"])
                reason = self.publish(plan, "hold", now)
            if reason:
                self.detach(group, now, reason)
                info.update(phase="detaching", reason=reason)
                continue
            info.update(
                phase=plan.phase,
                generation=plan.generation,
                since_ms=plan.since,
                waiting=plan.waiting(),
                sent=plan.sent,
                confirmed=plan.confirmed,
                renewals=plan.renewals,
                ranges={b: band._asdict() for b, band in plan.ranges.items()},
            )
        return (
            dict(bots=bots, groups=details)
            if preview
            else dict(epoch=self.epoch, heartbeat_ms=now, bots=bots, groups=details, draining=self.draining)
        )

    def status(self, now):
        state = read_json(self.directory / "service-state.json")
        if "groups" not in state:
            state = {}
        groups, bots = self.scan(now)
        age = now - state.get("heartbeat_ms", 0)
        state.update(age_ms=age if state else None, bots=bots)
        for group, info in state.setdefault("groups", {}).items():
            if info["phase"] not in ("steady", "positioning"):
                continue
            members = groups[group]
            if not 0 <= age <= FRESH:
                reason = "heartbeat_stale"
            elif members.keys() != info["confirmed"].keys():
                reason = "members_changed"
            elif any(msg["lease_until_ms"] <= now + MARGIN for msg in info["confirmed"].values()):
                reason = "lease_expired"
            else:
                reason = grouping(members)[1]
                for bot, sample in members.items():
                    ack = sample.applied
                    if (
                        (not matches(ack, info["confirmed"][bot]) and not matches(ack, info["sent"][bot]))
                        or any(info["sent"][bot][k] != v for k, v in sample.identity._asdict().items())
                        or ack.get("result") not in ("positioning", "active")
                    ):
                        reason = "unconfirmed"
                    elif ack["result"] == "positioning":
                        info["phase"] = "positioning"
            if reason:
                info.update(phase="unknown", reason=reason)
        return state

    def run(self, retry):
        stopped = False

        def stop(*_):
            nonlocal stopped
            stopped = True

        signal.signal(signal.SIGINT, stop)
        signal.signal(signal.SIGTERM, stop)
        path = self.directory / "service-state.json"
        offset = time.time_ns() - time.monotonic_ns()

        def now():
            return (time.monotonic_ns() + offset) // 1_000_000

        self.start(now(), retry)
        try:
            while not stopped:
                start = now()
                if abs(time.time_ns() // 1_000_000 - start) > 1000:
                    raise OSError("墙钟与单调时钟偏差超过 1 秒")
                replace(path, json.dumps(self.tick(start)))
                time.sleep(max(0, start + POLL - now()) / 1000)
        finally:
            for plan in self.plans.values():
                for bot, msg in plan.sent.items():
                    self.release(bot, msg, now())
            replace(
                path,
                json.dumps(dict(epoch=self.epoch, heartbeat_ms=now(), stopped=True, groups={}, draining=self.draining)),
            )
            for plan in self.plans.values():
                self.event(now(), plan, "detaching", reason="shutdown", renewals=plan.renewals)


def main(argv=None):
    parser = argparse.ArgumentParser(description="按游戏队伍和地图动态协调 Hunt 分区")
    sub = parser.add_subparsers(dest="action", required=True)
    for action in ("run", "plan", "status"):
        command = sub.add_parser(action, allow_abbrev=False)
        command.add_argument("environment", choices=("dev", "live"))
        if action == "run":
            command.add_argument("--allow-live", action="store_true")
            command.add_argument("--retry-attach", action="store_true")
    args = parser.parse_args(argv)
    if args.action == "run" and args.environment == "live" and not args.allow_live:
        parser.error("常驻服需要独立授权并指定 --allow-live")
    try:
        common = subprocess.check_output(
            ["git", "-C", Path(__file__).resolve().parent, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            text=True,
        )
        fleet = Fleet(Path(common.strip()).parent, args.environment)
        if args.action == "run":
            with fleet.locked():
                fleet.run(args.retry_attach)
            return 0
        now = time.time_ns() // 1_000_000
        result = fleet.tick(now, preview=True) if args.action == "plan" else fleet.status(now)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except BlockingIOError as error:
        print(f"协调锁冲突: {error}", file=sys.stderr)
        return 3
    except (OSError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 4
