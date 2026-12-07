import { describe, it, expect, vi, beforeEach } from 'vitest';

const rpc = vi.fn();
vi.mock('../supabase', () => ({ supabase: { rpc: (...a) => rpc(...a) } }));

const cap = vi.hoisted(() => ({ native: true, platform: 'ios' }));
vi.mock('@capacitor/core', () => ({
  Capacitor: { isNativePlatform: () => cap.native, getPlatform: () => cap.platform },
}));

const ln = vi.hoisted(() => ({
  perm: 'granted',
  pending: [],
  checkPermissions: vi.fn(),
  requestPermissions: vi.fn(),
  getPending: vi.fn(),
  cancel: vi.fn(async () => {}),
  schedule: vi.fn(async () => {}),
  createChannel: vi.fn(async () => {}),
  addListener: vi.fn(),
}));
vi.mock('@capacitor/local-notifications', () => ({ LocalNotifications: ln }));

import {
  buildNotifications, syncNativeReminders, clearNativeReminders, requestNativeReminderPermission, onNativeReminderTap,
} from '../local-reminders';

const NOW = Date.parse('2026-12-07T07:00:00Z'); // 09:00 Cairo
const item = (id, at, extra = {}) => ({
  item_id: id, day: '2026-12-07', at, at_time: '10:00', title_en: 'Neck release', title_ar: 'فك الرقبة',
  sets_reps: '2 × 10', sets_reps_ar: '٢ × ١٠', ...extra,
});

beforeEach(() => {
  vi.clearAllMocks();
  cap.native = true; cap.platform = 'ios';
  ln.perm = 'granted';
  ln.pending = [];
  ln.checkPermissions.mockImplementation(async () => ({ display: ln.perm }));
  ln.requestPermissions.mockImplementation(async () => ({ display: 'granted' }));
  ln.getPending.mockImplementation(async () => ({ notifications: ln.pending }));
  ln.addListener.mockImplementation(async () => ({ remove: vi.fn() }));
});

describe('buildNotifications', () => {
  it('keeps future rows only, in time order, capped at 60, in the app language', () => {
    const items = [
      item('late', '2026-12-07T12:00:00+02:00'),
      item('past', '2026-12-07T08:30:00+02:00'),
      item('early', '2026-12-07T10:00:00+02:00'),
      item('bad', 'not a date'),
    ];
    const en = buildNotifications(items, 'en', NOW);
    expect(en.map((n) => n.extra.item)).toEqual(['early', 'late']);
    expect(en[0]).toMatchObject({
      title: 'Time for Neck release', body: '2 × 10 · Tap to tick it off.',
      extra: { kind: 'routine', item: 'early', day: '2026-12-07', open: 'today' },
    });
    expect(en[0].schedule.at.toISOString()).toBe('2026-12-07T08:00:00.000Z');
    expect(new Set(en.map((n) => n.id)).size).toBe(2);

    const ar = buildNotifications([item('x', '2026-12-07T10:00:00+02:00', { sets_reps_ar: null })], 'ar', NOW);
    expect(ar[0].title).toBe('وقت فك الرقبة');
    expect(ar[0].body).toBe('2 × 10 · دوس علشان تعلّم عليه.');

    const many = Array.from({ length: 80 }, (_, i) => item(`i${i}`, new Date(NOW + (i + 1) * 60000).toISOString()));
    expect(buildNotifications(many, 'en', NOW)).toHaveLength(60);
  });
});

describe('syncNativeReminders', () => {
  it('replaces only our pending reminders with the server plan', async () => {
    ln.pending = [{ id: 710003, extra: { kind: 'routine' } }, { id: 5, extra: { kind: 'other' } }];
    const soon = new Date(Date.now() + 3600e3).toISOString();
    rpc.mockResolvedValue({ data: { enabled: true, timezone: 'Africa/Cairo', items: [item('a', soon)] }, error: null });
    await expect(syncNativeReminders({ lang: 'en' })).resolves.toBe(1);
    expect(rpc).toHaveBeenCalledWith('my_reminder_schedule', { p_days: 7 });
    expect(ln.cancel).toHaveBeenCalledWith({ notifications: [{ id: 710003 }] });
    expect(ln.schedule).toHaveBeenCalledTimes(1);
    expect(ln.schedule.mock.calls[0][0].notifications[0].extra.item).toBe('a');
    expect(ln.createChannel).not.toHaveBeenCalled(); // iOS has no channels
  });

  it('clears and schedules nothing when reminders are off, or not allowed', async () => {
    ln.pending = [{ id: 710000, extra: { kind: 'routine' } }];
    rpc.mockResolvedValue({ data: { enabled: false, items: [] }, error: null });
    await expect(syncNativeReminders()).resolves.toBe(0);
    expect(ln.cancel).toHaveBeenCalledTimes(1);
    expect(ln.schedule).not.toHaveBeenCalled();

    vi.clearAllMocks();
    ln.perm = 'denied';
    await expect(syncNativeReminders()).resolves.toBe(0);
    expect(rpc).not.toHaveBeenCalled();
    expect(ln.schedule).not.toHaveBeenCalled();
  });

  it('makes the Android channel once, and does nothing outside the phone app', async () => {
    cap.platform = 'android';
    rpc.mockResolvedValue({ data: { enabled: true, items: [item('a', new Date(Date.now() + 3600e3).toISOString())] }, error: null });
    await syncNativeReminders();
    expect(ln.createChannel).toHaveBeenCalledWith(expect.objectContaining({ id: 'routine' }));
    expect(ln.schedule.mock.calls[0][0].notifications[0].channelId).toBe('routine');

    vi.clearAllMocks();
    cap.native = false;
    await expect(syncNativeReminders()).resolves.toBe(0);
    await clearNativeReminders();
    expect(rpc).not.toHaveBeenCalled();
    expect(ln.getPending).not.toHaveBeenCalled();
  });
});

describe('permission and taps', () => {
  it('asks only when the phone has not been asked yet', async () => {
    ln.perm = 'prompt';
    await expect(requestNativeReminderPermission()).resolves.toBe('granted');
    expect(ln.requestPermissions).toHaveBeenCalledTimes(1);
    ln.perm = 'denied';
    await expect(requestNativeReminderPermission()).resolves.toBe('denied');
    expect(ln.requestPermissions).toHaveBeenCalledTimes(1);
  });

  it('a tap on a routine reminder opens Today at that row', () => {
    const cb = vi.fn();
    onNativeReminderTap(cb);
    const handler = ln.addListener.mock.calls[0][1];
    handler({ notification: { extra: { kind: 'routine', item: 'i-9' } } });
    handler({ notification: { extra: { kind: 'other' } } });
    expect(cb).toHaveBeenCalledTimes(1);
    expect(cb).toHaveBeenCalledWith({ open: 'today', item: 'i-9' });
  });
});
