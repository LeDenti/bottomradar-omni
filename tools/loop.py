"""Drive, watch and measure the BottomRadar Omni loop.

  python3 tools/loop.py watch   # record every log of the loop on both chains (Ctrl-C to stop)
  python3 tools/loop.py drive   # play the demo market: one swap per candle on the pool
  python3 tools/loop.py report  # latency per leg + replay of every decision by the reference model
  python3 tools/loop.py relay   # LOCAL ONLY: stand in for Reactive Network between two anvil nodes

Only the standard library and Foundry's `cast` are needed. The deployer key is read from
KEY_FILE (default ~/.reactive-omni-secrets/testnet.key) and never printed.
"""
from __future__ import annotations

import json
import os
import statistics
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import reference  # noqa: E402

ENV_FILE = Path(os.environ.get("DEPLOYMENTS", ROOT / "deployments" / "base-sepolia.env"))
RUN_DIR = Path(os.environ.get("RUN_DIR", ROOT / "runs" / "latest"))
BASE_RPC = os.environ.get("BASE_RPC", "https://sepolia.base.org")
LASNA_RPC = os.environ.get("LASNA_RPC", "https://lasna-rpc.rnk.dev/")
KEY_FILE = Path(os.environ.get("KEY_FILE", Path.home() / ".reactive-omni-secrets" / "testnet.key"))
ROUTER = "0x1689E7B1F10000AE47eBfE339a4f69dECd19F602"
PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585"
SYSTEM = "0x8888888888888888888888888888888888888888"
POLL = float(os.environ.get("POLL", "0.25"))

SIGS = {
    "Sync": "Sync(uint112,uint112)",
    "Bought": "Bought(uint64,uint8,uint256,uint256,uint256)",
    "Sold": "Sold(uint64,uint256,uint256,int256)",
    "Skipped": "Skipped(uint64,uint8)",
    "PriceSeen": "PriceSeen(uint256,uint256)",
    "CandleClosed": "CandleClosed(uint256,uint256,uint256,bool)",
    "Decision": "Decision(uint64,uint8,uint8,uint256,uint256,uint256)",
    "Retried": "Retried(uint64,uint8)",
    "Filled": "Filled(uint64,uint8,uint256,uint256,uint256)",
    "Answered": "Answered(uint64,uint8)",
}


def sh(*args: str) -> str:
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout.strip()


TOPIC = {sh("cast", "keccak", sig).lower(): name for name, sig in SIGS.items()}


def env() -> dict:
    out = {}
    for line in ENV_FILE.read_text().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def rpc(url: str, method: str, params: list, retries: int = 5):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for i in range(retries):
        try:
            req = urllib.request.Request(url, body, {"Content-Type": "application/json", "User-Agent": "reactive-omni"})
            with urllib.request.urlopen(req, timeout=15) as r:
                res = json.loads(r.read())
            if "error" in res:
                raise RuntimeError(res["error"])
            return res["result"]
        except Exception:
            if i == retries - 1:
                raise
            time.sleep(0.5 * (i + 1))


def words(data: str) -> list[int]:
    d = data[2:]
    return [int(d[i:i + 64], 16) for i in range(0, len(d), 64)]


def signed(x: int) -> int:
    return x - (1 << 256) if x >> 255 else x


# --------------------------------------------------------------------------- watch

class Watcher(threading.Thread):
    def __init__(self, chain: str, url: str, addresses: list[str], sink, stop: threading.Event):
        super().__init__(daemon=True)
        self.chain, self.url, self.addresses, self.sink, self.stop = chain, url, addresses, sink, stop
        self.ts_cache: dict[int, int] = {}

    def block_ts(self, n: int) -> int:
        if n not in self.ts_cache:
            self.ts_cache[n] = int(rpc(self.url, "eth_getBlockByNumber", [hex(n), False])["timestamp"], 16)
        return self.ts_cache[n]

    def run(self):
        nxt = int(rpc(self.url, "eth_blockNumber", []), 16) + 1
        while not self.stop.is_set():
            try:
                head = int(rpc(self.url, "eth_blockNumber", []), 16)
                if head >= nxt:
                    to = min(head, nxt + 500)
                    logs = rpc(self.url, "eth_getLogs", [{"fromBlock": hex(nxt), "toBlock": hex(to), "address": self.addresses}])
                    seen = time.time()
                    for lg in logs:
                        name = TOPIC.get(lg["topics"][0].lower())
                        if not name:
                            continue
                        n = int(lg["blockNumber"], 16)
                        self.sink({
                            "chain": self.chain, "event": name, "block": n, "block_ts": self.block_ts(n),
                            "tx": lg["transactionHash"], "tx_index": int(lg["transactionIndex"], 16),
                            "log_index": int(lg["logIndex"], 16), "address": lg["address"].lower(),
                            "topics": lg["topics"], "data": lg["data"], "seen": seen,
                        })
                    nxt = to + 1
            except Exception as e:  # keep watching through RPC hiccups
                print(f"[{self.chain}] {e}", file=sys.stderr)
            time.sleep(POLL)


def cmd_watch():
    e = env()
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    out = open(RUN_DIR / "events.jsonl", "a")
    lock = threading.Lock()

    def sink(rec):
        with lock:
            out.write(json.dumps(rec) + "\n")
            out.flush()
            print(f"{time.strftime('%H:%M:%S')} {rec['chain']:5s} {rec['event']:12s} block {rec['block']} {rec['tx'][:12]}")

    stop = threading.Event()
    ws = [Watcher("base", BASE_RPC, [e["PAIR"], e["VAULT"]], sink, stop),
          Watcher("lasna", LASNA_RPC, [e["BRAIN"]], sink, stop)]
    for w in ws:
        w.start()
    print(f"watching pair {e['PAIR']}, vault {e['VAULT']} (Base Sepolia) and brain {e['BRAIN']} (Lasna) -> {RUN_DIR}")
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        stop.set()


# --------------------------------------------------------------------------- drive

def reserves(e) -> tuple[int, int]:
    raw = sh("cast", "call", e["PAIR"], "getReserves()(uint112,uint112,uint32)", "--rpc-url", BASE_RPC).split("\n")
    r0, r1 = (int(x.split()[0]) for x in raw[:2])
    return (r0, r1) if e["BASE_IS_T0"] == "true" else (r1, r0)


def cmd_drive():
    e = env()
    pk = KEY_FILE.read_text().strip()
    candle = int(os.environ.get("CANDLE", e.get("CANDLE", "30")))
    me = e["DEPLOYER"]
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    out = open(RUN_DIR / "drive.jsonl", "a")
    path = reference.scenario()
    start = int(os.environ.get("FROM", "0"))
    print(f"{len(path) - start} candles of {candle}s")
    for i, (phase, rel) in enumerate(path[start:], start):
        t_next = time.time() + candle
        r_base, r_quote = reserves(e)
        pool = reference.Pool(r_base, r_quote)
        target = int(rel / 3000.0 * 3000 * 10**18)
        side, amt = pool.trade_to(target)
        tin, tout = (e["WETH"], e["USD"]) if side == "sell" else (e["USD"], e["WETH"])
        t_send = time.time()
        res = json.loads(sh("cast", "send", "--json", "--rpc-url", BASE_RPC, "--private-key", pk, ROUTER,
                            "swapExactTokensForTokens(uint256,uint256,address[],address,uint256)",
                            str(amt), "0", f"[{tin},{tout}]", me, "99999999999"))
        t_rcpt = time.time()
        rec = {"i": i, "phase": phase, "side": side, "amount": str(amt), "target": rel, "tx": res["transactionHash"],
               "block": int(res["blockNumber"], 16), "t_send": t_send, "t_receipt": t_rcpt, "status": res["status"]}
        out.write(json.dumps(rec) + "\n")
        out.flush()
        print(f"{i:3d} {phase:12s} {side:4s} target {rel:8.2f}  tx {rec['tx'][:12]}  {t_rcpt - t_send:4.1f}s")
        time.sleep(max(0.0, t_next - time.time()))


# --------------------------------------------------------------------------- report

def load(name):
    p = RUN_DIR / name
    return [json.loads(l) for l in p.read_text().splitlines() if l.strip()] if p.exists() else []


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))] if xs else float("nan")


def cmd_report():
    e = env()
    ev = load("events.jsonl")
    drive = {d["tx"].lower(): d for d in load("drive.jsonl")}
    base = [x for x in ev if x["chain"] == "base"]
    lasna = sorted([x for x in ev if x["chain"] == "lasna"], key=lambda x: (x["block"], x["tx_index"], x["log_index"]))

    seen_sync = {x["tx"].lower(): x for x in base if x["event"] == "Sync"}
    price_seen = {}
    for x in lasna:
        if x["event"] == "PriceSeen":
            price_seen.setdefault("0x%064x" % int(x["topics"][1], 16), x)
    vault_by_nonce = {}
    for x in base:
        if x["event"] in ("Bought", "Sold", "Skipped"):
            vault_by_nonce.setdefault(int(x["topics"][1], 16), x)

    rows = []
    # Leg 1: every origin Sync -> its react() on Lasna
    for tx, s in seen_sync.items():
        r = price_seen.get(tx)
        if not r:
            continue
        d = drive.get(tx)
        t0 = d["t_receipt"] if d else s["seen"]
        rows.append({"origin_tx": tx, "react_tx": r["tx"], "origin_block_ts": s["block_ts"], "react_block_ts": r["block_ts"],
                     "wall_origin_to_react": r["seen"] - t0, "block_origin_to_react": r["block_ts"] - s["block_ts"],
                     "decision": "", "callback_tx": "", "wall_total": "", "block_total": ""})
    by_origin = {r["origin_tx"]: r for r in rows}
    # Leg 2: decisions -> the vault's answer on Base Sepolia
    loops = []
    for x in lasna:
        if x["event"] != "Decision":
            continue
        w = words(x["data"])
        nonce = int(x["topics"][1], 16)
        kind, reason, quote_in, trig, origin = w[0], w[1], w[2], w[3], "0x%064x" % w[4]
        v = vault_by_nonce.get(nonce)
        r = by_origin.get(origin)
        if not (v and r):
            continue
        d = drive.get(origin)
        t0 = d["t_receipt"] if d else seen_sync[origin]["seen"]
        r.update({"decision": f"{'BUY' if kind == 1 else 'SELL'} #{nonce} reason {reason:#04x} {quote_in / 1e18:.0f} tUSD -> {v['event']}",
                  "callback_tx": v["tx"], "wall_total": v["seen"] - t0, "block_total": v["block_ts"] - r["origin_block_ts"],
                  "wall_react_to_callback": v["seen"] - x["seen"]})
        loops.append(r)

    RUN_DIR.mkdir(parents=True, exist_ok=True)
    with open(RUN_DIR / "loops.csv", "w") as f:
        cols = ["origin_tx", "react_tx", "callback_tx", "decision", "wall_origin_to_react", "block_origin_to_react",
                "wall_total", "block_total"]
        f.write(",".join(cols) + "\n")
        for r in rows:
            f.write(",".join(f"{r.get(c, ''):.3f}" if isinstance(r.get(c), float) else str(r.get(c, "")) for c in cols) + "\n")

    leg1 = [r["wall_origin_to_react"] for r in rows]
    tot = [r["wall_total"] for r in loops]
    lines = [f"# Loop measurements ({time.strftime('%Y-%m-%d %H:%M')})", "",
             f"Pair `{e['PAIR']}`, vault `{e['VAULT']}` on Base Sepolia; brain `{e['BRAIN']}` on Reactive Lasna.", "",
             "| leg | n | median | p90 | max |", "|---|---|---|---|---|"]
    for label, xs in (("origin swap mined -> react() seen on Lasna (wall clock)", leg1),
                      ("origin swap mined -> vault callback seen on Base Sepolia (wall clock)", tot)):
        if xs:
            lines.append(f"| {label} | {len(xs)} | {statistics.median(xs):.2f} s | {pct(xs, .9):.2f} s | {max(xs):.2f} s |")
    lines += ["", "Full loops (origin event -> Reactive decision -> callback):", ""]
    for r in loops:
        lines.append(f"- {r['decision']}: origin `{r['origin_tx']}` -> react `{r['react_tx']}` -> callback `{r['callback_tx']}` "
                     f"({r['wall_total']:.2f} s wall clock, {r['block_total']} s by block timestamps)")
    lines += ["", replay(lasna, base)]
    (RUN_DIR / "report.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def replay(lasna, base) -> str:
    """Feed the reference model what the brain saw, in the brain's order; compare every number."""
    e = env()
    model = reference.Brain(int(e.get("CANDLE", "30")), 10 * 10**18)
    vault_ev = {}
    for x in base:
        if x["event"] in ("Bought", "Sold", "Skipped"):
            vault_ev.setdefault(int(x["topics"][1], 16), x)
    chain_candles, chain_decisions, model_decisions = [], [], []
    for x in lasna:
        w = words(x["data"])
        if x["event"] == "PriceSeen":
            d = model.on_price(x["block_ts"], w[0])
            if d:
                model_decisions.append(d)
        elif x["event"] == "CandleClosed":
            chain_candles.append((int(x["topics"][1], 16), w[0], w[1], bool(w[2])))
        elif x["event"] == "Decision":
            chain_decisions.append((int(x["topics"][1], 16), w[0], w[1], w[2], w[3]))
        elif x["event"] == "Filled":
            nonce = int(x["topics"][1], 16)
            v = vault_ev.get(nonce)
            if v and v["event"] == "Bought":
                vw = words(v["data"])
                model.on_bought(nonce, vw[1], vw[2], vw[3])
            elif v and v["event"] == "Sold":
                model.on_sold(nonce)
        elif x["event"] == "Answered":
            model.on_skipped(int(x["topics"][1], 16), w[0])
    n = min(len(chain_candles), len(model.candles))
    bad_c = [i for i in range(n) if chain_candles[i] != model.candles[i]]
    m = min(len(chain_decisions), len(model_decisions))
    bad_d = [i for i in range(m) if chain_decisions[i] != model_decisions[i]]
    ok = not bad_c and not bad_d and len(chain_candles) == len(model.candles) and len(chain_decisions) == len(model_decisions)
    return (f"Reference replay: {len(chain_candles)} candle closes on-chain vs {len(model.candles)} in the model, "
            f"{len(chain_decisions)} decisions vs {len(model_decisions)}; mismatched candles {len(bad_c)}, decisions {len(bad_d)} "
            f"-> {'IDENTICAL' if ok else 'DIFFERENT'}")


# --------------------------------------------------------------------------- relay (local rehearsal only)

def cmd_relay():
    """Plays Reactive Network between two local anvil nodes: Base fork (8545) and fake Lasna (8546)."""
    assert "127.0.0.1" in BASE_RPC and "127.0.0.1" in LASNA_RPC, "the relay is for local anvil nodes only"
    e = env()
    for url, who in ((LASNA_RPC, SYSTEM), (BASE_RPC, PROXY)):
        rpc(url, "anvil_impersonateAccount", [who])
        rpc(url, "anvil_setBalance", [who, hex(10**20)])
    done = 0
    nxt = int(rpc(BASE_RPC, "eth_blockNumber", []), 16) + 1
    sync_t, vault_ts = sh("cast", "keccak", SIGS["Sync"]).lower(), {sh("cast", "keccak", SIGS[k]).lower() for k in ("Bought", "Sold", "Skipped")}
    print("relay running")
    while True:
        head = int(rpc(BASE_RPC, "eth_blockNumber", []), 16)
        if head >= nxt:
            logs = rpc(BASE_RPC, "eth_getLogs", [{"fromBlock": hex(nxt), "toBlock": hex(head), "address": [e["PAIR"], e["VAULT"]]}])
            for lg in logs:
                t0 = lg["topics"][0].lower()
                if not ((lg["address"].lower() == e["PAIR"].lower() and t0 == sync_t) or
                        (lg["address"].lower() == e["VAULT"].lower() and t0 in vault_ts)):
                    continue
                t = [int(x, 16) for x in lg["topics"]] + [0] * (4 - len(lg["topics"]))
                rec = (f"(84532,{lg['address']},{t[0]},{t[1]},{t[2]},{t[3]},{lg['data']},{int(lg['blockNumber'], 16)},"
                       f"{len(lg['topics'])},{int(lg['blockHash'], 16)},{int(lg['transactionHash'], 16)},{int(lg['logIndex'], 16)})")
                sh("cast", "send", "--unlocked", "--from", SYSTEM, "--rpc-url", LASNA_RPC, e["BRAIN"],
                   "react((uint256,address,uint256,uint256,uint256,uint256,bytes,uint256,uint256,uint256,uint256,uint256))", rec)
            nxt = head + 1
        count = int(sh("cast", "call", SYSTEM, "callbackCount()(uint256)", "--rpc-url", LASNA_RPC).split()[0])
        while done < count:
            raw = sh("cast", "call", SYSTEM, "callbackAt(uint256)((uint256,address,uint64,bytes))", str(done), "--rpc-url", LASNA_RPC)
            parts = raw.strip("()").split(", ")
            recipient, gas, payload = parts[1], parts[2].split()[0], parts[3]
            payload = payload[:10] + "%064x" % int(e["BRAIN"], 16) + payload[74:]
            sh("cast", "send", "--unlocked", "--from", PROXY, "--rpc-url", BASE_RPC, "--gas-limit", str(int(gas) + 200_000),
               recipient, payload)
            done += 1
        time.sleep(POLL)


if __name__ == "__main__":
    {"watch": cmd_watch, "drive": cmd_drive, "report": cmd_report, "relay": cmd_relay}[sys.argv[1]]()
