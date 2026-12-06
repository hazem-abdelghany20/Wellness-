import { Capacitor } from '@capacitor/core';
import { LocalNotifications, type LocalNotificationSchema } from '@capacitor/local-notifications';
import { supabase } from './supabase';

// Routine reminders inside the phone app (iOS / Android, Capacitor).
//
// The web app gets routine reminders as Web Push from the server (push.ts).
// The phone app is not a browser, so it schedules them on the phone itself:
// it asks the server for my next days of timed rows (my_reminder_schedule —
// already without muted rows and rows I ticked) and hands them to the phone
// as local notifications. Nothing leaves the phone; they fire offline too.
//
// The plan is redone (syncNativeReminders) when the app opens or comes back
// to the front, after a tick / untick, after a mute, and when reminders are
// switched on. iOS keeps at most 64 pending notifications: we keep ≤ 60.

export type NativePermission = 'granted' | 'denied' | 'prompt';

export interface ReminderScheduleItem {
  item_id: string;
  day: string;            // company date, YYYY-MM-DD
  at: string;             // exact instant (ISO, with zone)
  at_time: string;        // 'HH:MM' company time
  title_en: string | null;
  title_ar: string | null;
  sets_reps: string | null;
  sets_reps_ar: string | null;
}

export interface ReminderSchedule {
  enabled: boolean;
  timezone: string;
  items: ReminderScheduleItem[];
}

const MAX_PENDING = 60;
const ID_BASE = 710000;           // our ids: ID_BASE … ID_BASE + MAX_PENDING - 1
const CHANNEL_ID = 'routine';

export function isNativeApp(): boolean {
  try { return Capacitor.isNativePlatform(); } catch { return false; }
}

const isOurs = (n: { id: number; extra?: any }) =>
  n?.extra?.kind === 'routine' || (n.id >= ID_BASE && n.id < ID_BASE + MAX_PENDING);

function toPermission(state: string | undefined): NativePermission {
  if (state === 'granted') return 'granted';
  if (state === 'denied') return 'denied';
  return 'prompt';
}

// Where the phone stands for notifications (never prompts).
export async function nativeReminderPermission(): Promise<NativePermission> {
  if (!isNativeApp()) return 'denied';
  const p = await LocalNotifications.checkPermissions();
  return toPermission(p.display);
}

// Ask the phone for permission (call it from a tap).
export async function requestNativeReminderPermission(): Promise<NativePermission> {
  if (!isNativeApp()) return 'denied';
  const current = await nativeReminderPermission();
  if (current !== 'prompt') return current;
  const p = await LocalNotifications.requestPermissions();
  return toPermission(p.display);
}

export async function getReminderSchedule(days = 7): Promise<ReminderSchedule> {
  const { data, error } = await supabase.rpc('my_reminder_schedule', { p_days: days });
  if (error) throw error;
  const d = (data ?? {}) as Partial<ReminderSchedule>;
  return { enabled: !!d.enabled, timezone: d.timezone || '', items: Array.isArray(d.items) ? d.items : [] };
}

// The schedule → the phone's notifications (future only, ≤ 60, in time order).
export function buildNotifications(
  items: ReminderScheduleItem[], lang: 'en' | 'ar' = 'en', now: number = Date.now(),
): LocalNotificationSchema[] {
  const ar = lang === 'ar';
  return items
    .map((it) => ({ it, at: new Date(it.at) }))
    .filter(({ at }) => Number.isFinite(at.getTime()) && at.getTime() > now + 5000)
    .sort((a, b) => a.at.getTime() - b.at.getTime())
    .slice(0, MAX_PENDING)
    .map(({ it, at }, i) => {
      const name = (ar ? it.title_ar || it.title_en : it.title_en || it.title_ar) || (ar ? 'تمرينك' : 'Your exercise');
      const reps = ar ? it.sets_reps_ar || it.sets_reps : it.sets_reps || it.sets_reps_ar;
      const tail = ar ? 'دوس علشان تعلّم عليه.' : 'Tap to tick it off.';
      return {
        id: ID_BASE + i,
        title: ar ? `وقت ${name}` : `Time for ${name}`,
        body: reps ? `${reps} · ${tail}` : tail,
        schedule: { at, allowWhileIdle: true },
        channelId: CHANNEL_ID,
        threadIdentifier: 'routine',
        group: 'routine',
        extra: { kind: 'routine', item: it.item_id, day: it.day, open: 'today' },
      } as LocalNotificationSchema;
    });
}

async function cancelOurs(): Promise<void> {
  const { notifications } = await LocalNotifications.getPending();
  const ours = (notifications || []).filter(isOurs).map((n) => ({ id: n.id }));
  if (ours.length) await LocalNotifications.cancel({ notifications: ours });
}

let channelReady = false;
async function ensureChannel(): Promise<void> {
  if (channelReady || Capacitor.getPlatform() !== 'android') return;
  await LocalNotifications.createChannel({
    id: CHANNEL_ID, name: 'Routine reminders', description: 'A nudge at each routine time',
    importance: 4, visibility: 1, vibration: true,
  });
  channelReady = true;
}

// Redo the phone's routine reminders from the server. Returns how many are
// scheduled (0 when off, not allowed, or not the phone app). Calls in a row
// share one run; a call during a run runs once more after it.
let running: Promise<number> | null = null;
let again = false;
let lastLang: 'en' | 'ar' = 'en';

export function syncNativeReminders(opts: { lang?: 'en' | 'ar' } = {}): Promise<number> {
  if (opts.lang) lastLang = opts.lang;
  if (!isNativeApp()) return Promise.resolve(0);
  if (running) { again = true; return running; }
  running = (async () => {
    let n = 0;
    do {
      again = false;
      n = await syncOnce(lastLang);
    } while (again);
    return n;
  })().finally(() => { running = null; });
  return running;
}

async function syncOnce(lang: 'en' | 'ar'): Promise<number> {
  if ((await nativeReminderPermission()) !== 'granted') { await cancelOurs().catch(() => {}); return 0; }
  const plan = await getReminderSchedule(7);
  await cancelOurs();
  if (!plan.enabled || !plan.items.length) return 0;
  await ensureChannel().catch(() => {});
  const notifications = buildNotifications(plan.items, lang);
  if (notifications.length) await LocalNotifications.schedule({ notifications });
  return notifications.length;
}

// Remove every routine reminder this phone has scheduled.
export async function clearNativeReminders(): Promise<void> {
  if (!isNativeApp()) return;
  await cancelOurs();
}

// A tap on one of our reminders → cb({ open: 'today', item }). Returns an unsubscribe.
export function onNativeReminderTap(cb: (link: { open: 'today'; item: string | null }) => void): () => void {
  if (!isNativeApp()) return () => {};
  const handle = LocalNotifications.addListener('localNotificationActionPerformed', (action) => {
    const extra = action?.notification?.extra;
    if (extra?.kind === 'routine') cb({ open: 'today', item: typeof extra.item === 'string' ? extra.item : null });
  });
  return () => { handle.then((h) => h.remove()).catch(() => {}); };
}
