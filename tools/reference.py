"""Off-chain twin of LadderBrain + LadderVault, in the same integer arithmetic.

Two uses:
  * design the demo scenario (simulate a Uniswap V2 pool and see which candle fires what);
  * replay the prices the brain really saw on Lasna and check that every candle close,
    RSI value and decision matches the chain, number for number.
"""
from __future__ import annotations

import math
from dataclasses import dataclass, field

BPS = 10_000
# Example parameters for the public demo (not the settings of my bots).
LEVELS = [3000, 2000, 1200]
MULTS = [1, 2, 4]
REASON_REENGAGE = 0x80
MAX_GAP_FILL = 50


@dataclass
class Rule:
    rsi_period: int = 14
    exit_rsi_x100: int = 6800
    min_gain_bps: int = 200
    reengage_drop_bps: int = 800
    reengage_max: int = 3
    reengage_mult: int = 3


@dataclass
class Brain:
    candle_seconds: int
    unit_quote: int
    rule: Rule = field(default_factory=Rule)
    # market
    last_price: int = 0
    candle_start: int = 0
    candle_close: int = 0
    candle_index: int = 0
    prev_close: int = 0
    changes: int = 0
    sum_gain: int = 0
    sum_loss: int = 0
    avg_gain: int = 0
    avg_loss: int = 0
    rsi_x100: int = 0
    # position mirror
    base_qty: int = 0
    quote_cost: int = 0
    last_buy_price: int = 0
    levels_hit: int = 0
    reengaged: int = 0
    pending: tuple | None = None
    next_nonce: int = 1
    candles: list = field(default_factory=list)  # (index, close, rsi, ready)

    def rsi_ready(self) -> bool:
        return self.changes >= self.rule.rsi_period

    def avg_cost(self) -> int:
        return 0 if self.base_qty == 0 else self.quote_cost * 10**18 // self.base_qty

    def _close(self, close: int) -> None:
        idx = self.candle_index
        self.candle_index += 1
        if self.prev_close != 0:
            gain = close - self.prev_close if close > self.prev_close else 0
            loss = self.prev_close - close if close < self.prev_close else 0
            n = self.rule.rsi_period
            if self.changes < n:
                self.sum_gain += gain
                self.sum_loss += loss
                self.changes += 1
                if self.changes == n:
                    self.avg_gain = self.sum_gain // n
                    self.avg_loss = self.sum_loss // n
            else:
                self.avg_gain = (self.avg_gain * (n - 1) + gain) // n
                self.avg_loss = (self.avg_loss * (n - 1) + loss) // n
                self.changes += 1
            if self.changes >= n:
                if self.avg_loss == 0:
                    self.rsi_x100 = 5000 if self.avg_gain == 0 else 10_000
                else:
                    self.rsi_x100 = 10_000 - (10_000 * self.avg_loss) // (self.avg_loss + self.avg_gain)
        self.prev_close = close
        self.candles.append((idx, close, self.rsi_x100, self.changes >= self.rule.rsi_period))

    def on_price(self, now: int, price: int):
        """Returns a decision (kind, reason, quote_in, trigger_price) or None."""
        self.last_price = price
        closed = False
        if self.candle_start == 0:
            self.candle_start, self.candle_close = now, price
        elif now >= self.candle_start + self.candle_seconds:
            elapsed = (now - self.candle_start) // self.candle_seconds
            self._close(self.candle_close)
            for _ in range(min(elapsed - 1, MAX_GAP_FILL)):
                self._close(self.candle_close)
            self.candle_start += elapsed * self.candle_seconds
            self.candle_close = price
            closed = True
        else:
            self.candle_close = price
        if self.pending is not None:
            return None
        if closed and self.rsi_ready():
            new, mult = 0, 0
            for i, lvl in enumerate(LEVELS):
                bit = 1 << i
                if self.rsi_x100 <= lvl and not (self.levels_hit & bit):
                    new |= bit
                    mult += MULTS[i]
            if new:
                self.levels_hit |= new
                return self._order(1, new, mult * self.unit_quote, price)
        r = self.rule
        if self.base_qty > 0 and self.reengaged < r.reengage_max and self.last_buy_price > 0:
            if price <= self.last_buy_price * (BPS - r.reengage_drop_bps) // BPS:
                self.reengaged += 1
                return self._order(1, REASON_REENGAGE, r.reengage_mult * self.unit_quote, price)
        if closed and self.base_qty > 0 and self.rsi_ready() and self.rsi_x100 >= r.exit_rsi_x100:
            if price >= self.avg_cost() * (BPS + r.min_gain_bps) // BPS:
                return self._order(2, 0, 0, price)
        return None

    def _order(self, kind, reason, quote_in, price):
        nonce = self.next_nonce
        self.next_nonce += 1
        self.pending = (nonce, kind, reason, quote_in, price)
        return self.pending

    # answers from the vault
    def on_bought(self, nonce, quote_in, base_out, price):
        self.base_qty += base_out
        self.quote_cost += quote_in
        self.last_buy_price = price
        self._clear(nonce)

    def on_sold(self, nonce):
        self.base_qty = self.quote_cost = self.last_buy_price = 0
        self.levels_hit = self.reengaged = 0
        self._clear(nonce)

    def on_skipped(self, nonce, code):
        if code != 1:
            self._clear(nonce)

    def _clear(self, nonce):
        if self.pending and self.pending[0] == nonce:
            self.pending = None


@dataclass
class Pool:
    """Uniswap V2 constant product with the 0.3 % fee, base/quote view."""
    r_base: int
    r_quote: int

    def price(self) -> int:
        return self.r_quote * 10**18 // self.r_base

    @staticmethod
    def out(amount_in, r_in, r_out):
        if amount_in == 0:
            return 0
        a = amount_in * 997
        return a * r_out // (r_in * 1000 + a)

    def sell_base(self, amount):
        o = self.out(amount, self.r_base, self.r_quote)
        self.r_base += amount
        self.r_quote -= o
        return o

    def buy_base(self, quote_amount):
        o = self.out(quote_amount, self.r_quote, self.r_base)
        self.r_quote += quote_amount
        self.r_base -= o
        return o

    def trade_to(self, target_price: int):
        """Swap so the spot price lands on target. Returns ('sell'|'buy', amount_in)."""
        k = self.r_base * self.r_quote
        if target_price < self.price():
            new_base = math.isqrt(k * 10**18 // target_price)
            amt = (new_base - self.r_base) * 1000 // 997
            return ("sell", max(amt, 1))
        new_quote = math.isqrt(k * target_price // 10**18)
        amt = (new_quote - self.r_quote) * 1000 // 997
        return ("buy", max(amt, 1))


def scenario(start=3000.0):
    """The demo price path, one target per candle (relative moves)."""
    path = []
    p = start
    for i in range(15):                       # warm-up: a quiet market, RSI near 50
        p *= 1.006 if i % 2 == 0 else 0.995
        path.append(("warm-up", p))
    for _ in range(16):                       # a slow bleed: the ladder fills level by level
        p *= 0.985
        path.append(("bleed", p))
    path.append(("crash -12 %", p := p * 0.88))   # well under the last fill: re-engagement
    path.append(("flat", p := p * 1.001))
    path.append(("crash -12 %", p := p * 0.88))
    for _ in range(18):
        path.append(("rally", p := p * 1.03))      # RSI back over the exit level and price over cost: sell
    return path


def simulate(candle=30, unit=10 * 10**18, verbose=True):
    pool = Pool(100 * 10**18, 300_000 * 10**18)
    brain = Brain(candle, unit)
    vault = {"base": 0, "cost": 0}
    t = 1_000_000
    log = []
    for phase, target in scenario():
        t += candle
        side, amt = pool.trade_to(int(target * 10**18))
        pool.sell_base(amt) if side == "sell" else pool.buy_base(amt)
        d = brain.on_price(t, pool.price())
        line = f"{phase:12s} price {pool.price() / 1e18:9.2f}  rsi {brain.rsi_x100 / 100:6.2f}"
        if d:
            nonce, kind, reason, quote_in, trig = d
            if kind == 1:
                got = pool.buy_base(quote_in)
                brain.on_price(t, pool.price())  # the vault's swap emits Sync before Bought
                vault["base"] += got
                vault["cost"] += quote_in
                brain.on_bought(nonce, quote_in, got, quote_in * 10**18 // got)
                line += f"  BUY {quote_in / 1e18:.0f} tUSD (reason {reason:#04x})"
            else:
                qty = vault["base"]
                expected = Pool.out(qty, pool.r_base, pool.r_quote)
                if expected >= vault["cost"] * (BPS + brain.rule.min_gain_bps) // BPS:
                    got = pool.sell_base(qty)
                    brain.on_price(t, pool.price())
                    line += f"  SELL -> {got / 1e18:.2f} tUSD, pnl {(got - vault['cost']) / 1e18:+.2f}"
                    vault = {"base": 0, "cost": 0}
                    brain.on_sold(nonce)
                else:
                    brain.on_skipped(nonce, 7)
                    line += "  sell skipped (not in gain)"
        log.append(line)
        if verbose:
            print(line)
    return brain, log


if __name__ == "__main__":
    simulate()
