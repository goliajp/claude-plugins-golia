"""Derive bundle admission and budget from a lane's events in append order."""
from dataclasses import dataclass, field


@dataclass
class Bundle:
    id: str
    rounds: int = 0
    version: str = ""
    status: str = "open"
    protocol: int = 1
    returned: str = ""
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
        ready = {e["tag"]: (e.get("ready") or {}).get("rid") for e in events
                 if e.get("kind") == "lane.ready" and e.get("_lane") == lane and e.get("tag")}
        pending, unmet_at = {}, {}
        for event in events:
            tag = event.get("tag")
            body = event.get("bundle") or {}
            if (event.get("kind") == "bundle.close" and event.get("_lane") == lane
                    and body.get("result") == "unmet"):
                unmet_at[body["id"]] = event.get("ts") or 0
            if event.get("kind") == "lane.returned" and tag in ready:
                pending[event.get("id")] = (tag, ready[tag], event.get("ts") or 0)
            elif event.get("kind") == "lane.accepted":
                receipt = event.get("acceptance") or {}
                link = pending.get(receipt.get("returned"))
                if (link and ready.get(tag) == receipt.get("sourceRound") and tag != link[0]
                        and receipt.get("replaces") == link[0]
                        and receipt.get("bundle") in self.bound.get(ready[tag], {})):
                    pending.pop(receipt["returned"])
        for tag, rid, returned_at in pending.values():
            for name in self.bound.get(rid, {}):
                bundle = self.bundles[name]
                # A manual unmet disposition settles prior returns, including events in the same second.
                if bundle.protocol == 2 and returned_at > unmet_at.get(name, -1):
                    bundle.returned = tag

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
