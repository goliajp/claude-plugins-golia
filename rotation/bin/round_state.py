"""Derive bundle admission and budget from a lane's events in append order."""
from dataclasses import dataclass, field


@dataclass
class Return:
    id: str
    tag: str
    rid: str
    at: int
    order: int
    holders: set
    event: dict
    moved_by: str = ""
    state: str = "open"
    settled_by: str = ""


@dataclass
class Bundle:
    id: str
    rounds: int = 0
    version: str = ""
    status: str = "open"
    protocol: int = 1
    returned: str = ""
    returns: list = field(default_factory=list)
    deferred_return: str = ""
    budget_start: int = 0
    bindings: dict = field(default_factory=dict)

    def used(self, ends):
        return sum(rid in ends and ends[rid] > index >= self.budget_start
                   for rid, (index, _) in self.bindings.items())

    def next_number(self):
        return max((number for _, number in self.bindings.values()), default=0) + 1


class RoundState:
    def __init__(self, events):
        self.bundles = {}
        self.bound = {}
        self.unbundled = {}
        self.starts = set()
        self.ends = {}
        for index, event in enumerate(events):
            kind, rid = event.get("kind"), event.get("rotationId")
            if kind == "rotation.start" and rid:
                self.starts.add(rid)
            elif kind == "rotation.end" and rid:
                self.ends.setdefault(rid, index)
            elif kind == "round.unbundled" and rid:
                self.unbundled.setdefault(rid, event["round"])
            elif kind == "rplan.start" and rid:
                plan = event.get("rplan") or {}
                bundle_id, number = plan.get("bundle"), plan.get("n")
                if bundle_id and isinstance(number, int) and number > 0:
                    bundle = self.bundles.setdefault(bundle_id, Bundle(bundle_id))
                    bundle.bindings.setdefault(rid, (index, number))
                    self.bound.setdefault(rid, {})[bundle_id] = plan
            elif kind in ("bundle.open", "bundle.accept", "bundle.revise", "bundle.close", "bundle.park"):
                self.apply_bundle(kind, event.get("bundle") or {}, index, event.get("bundleProtocol", 1))

    def apply_bundle(self, kind, data, index, protocol):
        bundle_id = data.get("id")
        if not bundle_id:
            return
        bundle = self.bundles.setdefault(bundle_id, Bundle(bundle_id))
        # only an event carrying the page can convert a bundle
        if kind in ("bundle.open", "bundle.revise"):
            bundle.protocol = max(bundle.protocol, protocol)
        if kind == "bundle.close":
            bundle.status = data.get("result") or "closed"
        elif kind == "bundle.park":
            bundle.status = "parked"
        elif kind in ("bundle.accept", "bundle.revise"):
            if kind == "bundle.accept" or data.get("sha256"):
                bundle.version = data.get("sha256") or ""
            rounds = data.get("rounds")
            if isinstance(rounds, int) and rounds > 0:
                if kind == "bundle.accept" or data.get("resetBudget") or rounds > bundle.rounds:
                    bundle.budget_start = index
                bundle.rounds = rounds
            if kind == "bundle.revise" and (data.get("reopen") or data.get("sha256")):
                if bundle.status != "open":
                    bundle.budget_start = index
                bundle.status = "open"

    def apply_returns(self, events, lane):
        unmet_at = last_unmet(events, lane)
        for item in sorted(returns_of(events, lane, self), key=lambda r: r.order):
            if item.state != "open":
                continue
            for name in item.holders:
                bundle = self.bundles.get(name)
                # A manual unmet disposition settles prior returns, including events in the same second.
                if not bundle or bundle.protocol != 2 or item.at <= unmet_at.get(name, -1):
                    continue
                # a parked bundle holds its return until a revise reopens it
                if bundle.status == "parked":
                    bundle.deferred_return = item.tag
                    continue
                bundle.returned = item.tag
                bundle.returns.append(item)

    def next_action(self, rid, show_unbound=True):
        if rid and rid not in self.ends:
            if rid in self.bound:
                return "BOUND " + " ".join(self.bound[rid])
            if rid in self.unbundled:
                return f"UNBUNDLED {self.unbundled[rid]['kind']}"
            if show_unbound and rid in self.starts:
                return "UNBOUND"
        returned = [bundle for bundle in self.bundles.values() if bundle.returned]
        if len(returned) == 1:
            bundle = returned[0]
            if bundle.used(self.ends) >= bundle.rounds:
                return f"DECIDE {bundle.id}"
            return f"BIND {bundle.id} r{bundle.next_number()} (returned {bundle.returned})"
        if returned:
            return "DECIDE " + " ".join(bundle.id for bundle in returned)
        active = [bundle for bundle in self.bundles.values()
                  if bundle.status == "open" and bundle.version and bundle.rounds]
        if len(active) > 1:
            return "DECIDE " + " ".join(bundle.id for bundle in active)
        if not active:
            return "OPEN"
        bundle = active[0]
        if bundle.used(self.ends) >= bundle.rounds:
            return f"DECIDE {bundle.id}"
        return f"BIND {bundle.id} r{bundle.next_number()}"


def delivered_tags(events, lane):
    """tag -> the lane.ready that delivered it, for the lane's tags"""
    return {e["tag"]: e for e in events
            if e.get("kind") == "lane.ready" and e.get("_lane") == lane and e.get("tag")}


def last_unmet(events, lane):
    unmet_at = {}
    for event in events:
        body = event.get("bundle") or {}
        if event.get("kind") == "bundle.close" and event.get("_lane") == lane and body.get("result") == "unmet":
            unmet_at[body["id"]] = event.get("ts") or 0
    return unmet_at


def returns_of(events, lane, state=None):
    """every return of the lane's delivered tags, with its corrections and settlement applied"""
    if state is None:
        state = RoundState([e for e in events if e.get("_lane") == lane])
    delivered = delivered_tags(events, lane)
    found = []
    for event in events:
        tag = event.get("tag")
        if event.get("kind") == "lane.returned" and tag in delivered:
            rid = (delivered[tag].get("ready") or {}).get("rid")
            found.append(Return(event.get("id"), tag, rid, event.get("ts") or 0, len(found),
                                set(state.bound.get(rid, {})), event))
    by_id = {item.id: item for item in found if item.id}
    for event in events:
        kind = event.get("kind")
        if kind == "lane.return.withdrawn":
            item = by_id.get((event.get("withdrawal") or {}).get("returned"))
            if (item and item.state == "open" and item.tag == event.get("tag")
                    and event.get("_lane") == item.event.get("_lane")):
                item.state, item.settled_by = "withdrawn", event.get("id") or ""
        elif kind == "lane.return.moved":
            move = event.get("move") or {}
            item = by_id.get(move.get("returned"))
            if item and item.tag == event.get("tag") and event.get("_lane") == lane and move.get("to"):
                item.holders, item.at, item.moved_by = {move["to"]}, event.get("ts") or 0, event.get("id") or ""
        elif kind == "lane.accepted":
            receipt = event.get("acceptance") or {}
            item = by_id.get(receipt.get("returned"))
            source = (delivered.get(event.get("tag")) or {}).get("ready") or {}
            if (item and item.state == "open" and event.get("tag") != item.tag
                    and source.get("rid") and source.get("rid") == receipt.get("sourceRound")
                    and receipt.get("replaces") == item.tag
                    and receipt.get("bundle") in state.bound.get(source["rid"], {})):
                item.state, item.settled_by = "accepted", event.get("id") or ""
    unmet_at = last_unmet(events, lane)
    for item in found:
        current = [name for name in item.holders
                   if name in state.bundles and state.bundles[name].protocol == 2]
        if item.state == "open" and current and all(unmet_at.get(name, -1) >= item.at for name in current):
            item.state = "unmet"
            item.settled_by = "bundle close unmet on " + ", ".join(sorted(current))
    return found
