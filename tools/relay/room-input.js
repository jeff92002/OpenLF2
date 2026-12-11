// SPDX-License-Identifier: MIT
// One player's protocol-2 input at the authority (relay, direct host or its worker).
// Byte zero carries one-shot events. All other bytes describe the current held keys.
class RoomInputQueue {
  constructor(limit) {
    this.limit = limit;
    this.pending = [];
    this.held = RoomInputQueue.empty;
    this.received = false;
    this.silent = 0;
  }

  push(snapshot) {
    this.received = true;
    const previous = this.pending[this.pending.length - 1] || this.held;
    if (!snapshot[0] && snapshot.length === previous.length &&
        snapshot.every((byte, index) => index === 0 || byte === previous[index])) return;

    // At the hard limit resynchronise to the latest held keys. Carry forward unlock
    // and other event flags that have not yet been delivered; do not invent a chord.
    let events = snapshot[0] || 0;
    if (this.pending.length === this.limit) {
      for (const queued of this.pending) events |= queued[0] || 0;
      this.pending.length = 0;
    }
    // A packet may be a view into a much larger WebSocket message.
    const next = !snapshot.length && events ? new Uint8Array(1) : Uint8Array.from(snapshot);
    if (events) next[0] = events;
    this.pending.push(next);
  }

  get fresh() { return this.received || this.pending.length !== 0; }

  next(repeatLimit) {
    if (this.fresh) this.silent = 0;
    else if (++this.silent > repeatLimit) this.held = RoomInputQueue.empty;
    this.received = false;
    if (!this.pending.length) return this.held;
    const input = this.pending.shift();
    this.held = input;
    if (input[0]) {
      this.held = Uint8Array.from(input);
      this.held[0] = 0;
    }
    return input;
  }
}
RoomInputQueue.empty = new Uint8Array(0);
if (typeof module === 'object' && module.exports) module.exports = RoomInputQueue;
