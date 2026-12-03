/// <reference types="node" />
import assert from 'node:assert/strict';
import { after, beforeEach, describe, test } from 'node:test';
import {
  connectionDrops,
  connectionReturns,
  createPlan,
  createsOf,
  fakeApi,
  fakeCognito,
  getLostWriteCount,
  newId,
  relaunch,
  resetDevice,
  saveToDisk,
  shutDown,
  signInAs,
  signOutLocally,
  sleep,
  startApp,
  stopApp,
  tokenOf,
  waitFor,
} from '../../test/app.ts';

/// Sessions and the queue. A write belongs to the user who made it: it must not be lost
/// because a token could not be refreshed, and it must never be sent as somebody else.

beforeEach(resetDevice);
after(shutDown);

describe('a token that cannot be refreshed right now', () => {
  test('a 401 while Cognito is unreachable keeps the write, which lands once a token is issued', async () => {
    // Close to expiry, so the request path tries to refresh first - and cannot.
    await signInAs('alice', { expiresInMs: 10_000 });
    fakeCognito.mode = 'unreachable';
    fakeApi.respondWith((request) =>
      request.authorization === `Bearer ${tokenOf('alice')}`
        ? { status: 401 }
        : { status: 200, body: {} },
    );

    const app = startApp();
    const id = newId();
    const mutation = createPlan(app, id);

    await waitFor(() => createsOf(id).length >= 1, 'the stale token was tried');
    await sleep(1_500);

    assert.equal(getLostWriteCount(), 0, 'the write must not be reported lost');
    assert.notEqual(mutation.state.status, 'error', 'the write must still be queued');

    // The link recovers and Cognito answers again.
    fakeCognito.mode = 'issues';
    connectionDrops();
    connectionReturns();

    await waitFor(
      () => createsOf(id).some((r) => r.authorization?.startsWith('Bearer refreshed-alice')),
      'the write is sent with the refreshed token',
      10_000,
    );
  });
});

describe('Cognito answers, but not with a verdict on the session', () => {
  // Throttling or an error on Cognito's side says nothing about the refresh token. Read as
  // "the session is gone", it would sign the user out and turn the 401 into a refusal of
  // the write - which drops it.
  for (const mode of ['throttles', 'fails'] as const) {
    test(`a refresh that Cognito ${mode === 'throttles' ? 'throttles' : 'fails with a 500'} keeps the session and the write`, async () => {
      await signInAs('alice', { expiresInMs: 10_000 });
      fakeCognito.mode = mode;
      fakeApi.respondWith((request) =>
        request.authorization === `Bearer ${tokenOf('alice')}`
          ? { status: 401 }
          : { status: 200, body: {} },
      );

      const app = startApp();
      const id = newId();
      const mutation = createPlan(app, id);

      await waitFor(() => fakeCognito.calls >= 1, 'a refresh was attempted');
      await sleep(1_500);

      assert.equal(getLostWriteCount(), 0, 'the write must not be reported lost');
      assert.notEqual(mutation.state.status, 'error', 'the write must still be queued');

      fakeCognito.mode = 'issues';
      connectionDrops();
      connectionReturns();

      await waitFor(
        () => createsOf(id).some((r) => r.authorization?.startsWith('Bearer refreshed-alice')),
        'the write is sent with the refreshed token',
        10_000,
      );
    });
  }
});

describe('signing out with writes still queued', () => {
  test('the previous user\'s client sends nothing more once it is torn down', async () => {
    await signInAs('alice');

    let releaseFirst: (reply: { status: number }) => void = () => {};
    fakeApi.respondWith((request) =>
      request.body?.id === ids[0]
        ? new Promise((resolve) => (releaseFirst = resolve))
        : { status: 200, body: {} },
    );

    const app = startApp();
    const ids = [newId(), newId(), newId()];
    ids.forEach((id) => createPlan(app, id));
    await waitFor(() => fakeApi.requests.length === 1, 'the first write is on the wire');

    // Sign-out as AuthContext does it, then someone else signs in on the same phone.
    await saveToDisk(app, 'alice');
    stopApp(app);
    await signOutLocally();
    await signInAs('bob');

    releaseFirst({ status: 200 });
    await sleep(1_500);

    const sentAsBob = fakeApi.requests.filter((r) => r.authorization === `Bearer ${tokenOf('bob')}`);
    assert.equal(sentAsBob.length, 0, 'alice\'s writes must never go out with bob\'s token');
    assert.equal(fakeApi.requests.length, 1, 'a torn-down client must not keep draining its queue');
  });

  test('every write the user left behind is sent when that same user signs back in', async () => {
    await signInAs('alice');

    // The first write is cut off mid-flight by the sign-out.
    fakeApi.respondWith(() => new Promise(() => {}));

    const app = startApp();
    const ids = [newId(), newId(), newId()];
    ids.forEach((id) => createPlan(app, id));
    await waitFor(() => fakeApi.requests.length === 1, 'the first write is on the wire');

    await saveToDisk(app, 'alice');
    stopApp(app);
    await signOutLocally();
    fakeApi.dropConnections();

    fakeApi.respondWith(() => ({ status: 200, body: {} }));
    await signInAs('alice');
    await relaunch('alice');

    await waitFor(
      () => ids.every((id) => createsOf(id).some((r) => r.authorization === `Bearer ${tokenOf('alice')}`)),
      'all three of alice\'s writes reach the server as alice',
      8_000,
    );
  });
});
