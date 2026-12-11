// SPDX-License-Identifier: MIT
'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const RoomInputQueue = require('../room-input.js');

test('held keys from multiple slots, one-shot flags and expiry', () => {
  const queue = new RoomInputQueue(64);
  const payload = Uint8Array.of(3, 1, 0, 2, 8);
  queue.push(payload);
  queue.push(payload);
  payload[0] = 0;
  queue.push(payload);
  payload[4] = 0;
  queue.push(payload);
  const next = () => [...queue.next(1)];
  assert.deepEqual(next(), [3, 1, 0, 2, 8]);
  assert.deepEqual(next(), [3, 1, 0, 2, 8]);
  assert.deepEqual(next(), [0, 1, 0, 2, 0]);
  assert.equal(queue.fresh, false);
  assert.deepEqual(next(), [0, 1, 0, 2, 0]);
  assert.deepEqual(next(), []);
  queue.push(payload);
  assert.deepEqual(next(), [0, 1, 0, 2, 0]);
});

test('overflow keeps pending event flags and the latest held keys, including an empty release', () => {
  for (const release of [[], [4, 0, 0, 8]]) {
    const queue = new RoomInputQueue(2);
    queue.push(Uint8Array.of(1, 0, 0, 2));
    queue.push(Uint8Array.of(2, 0, 0, 4));
    queue.push(Uint8Array.from(release));
    assert.deepEqual([...queue.next(1)], release.length ? [7, 0, 0, 8] : [3]);
    assert.equal(queue.fresh, false);
    assert.deepEqual([...queue.next(1)], release.length ? [0, 0, 0, 8] : [0]);
  }
});
