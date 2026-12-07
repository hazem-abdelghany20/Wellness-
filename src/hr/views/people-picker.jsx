import React from 'react';
import { Badge } from '../../shared/components.jsx';
import { inputStyle } from '../../shared/authoring/ui.jsx';
import { fmtNum } from '../../shared/authoring/text.js';
import { libraryError } from '../../shared/authoring/errors.js';
import { listAssignablePeople } from '../../lib/supabase-routines';

// Loads the people HR can pick, the first time `active` is true.
export function useAssignablePeople(active, lang, load = listAssignablePeople) {
  const [state, setState] = React.useState({ people: [], loading: false, error: null });
  const started = React.useRef(false);
  const mounted = React.useRef(true);
  React.useEffect(() => () => { mounted.current = false; }, []);
  React.useEffect(() => {
    if (!active || started.current) return;
    started.current = true;
    setState({ people: [], loading: true, error: null });
    load().then(
      (people) => { if (mounted.current) setState({ people: people || [], loading: false, error: null }); },
      (e) => { if (mounted.current) setState({ people: [], loading: false, error: libraryError(e, lang) }); },
    );
  }, [active, load, lang]);
  return state;
}

// Search and tick people (members and invited people) for a routine.
// value / onChange: lower-case emails. people: [{ email, name, team, joined }].
export function PeoplePicker({ theme, lang, people = [], loading = false, error = null, value = [], onChange }) {
  const T = theme;
  const s = (en, ar) => (lang === 'ar' ? ar : en);
  const [q, setQ] = React.useState('');
  const picked = React.useMemo(() => new Set(value), [value]);

  const needle = q.trim().toLowerCase();
  const shown = needle
    ? people.filter((p) => [p.name, p.email, p.team].some((v) => String(v || '').toLowerCase().includes(needle)))
    : people;

  const toggle = (email) => {
    const next = new Set(picked);
    if (next.has(email)) next.delete(email); else next.add(email);
    onChange([...next]);
  };
  const addShown = () => onChange([...new Set([...value, ...shown.map((p) => p.email)])]);

  return (
    <div style={{ marginTop: 8 }}>
      <div style={{ display: 'flex', gap: 8, alignItems: 'center', flexWrap: 'wrap' }}>
        <input type="search" value={q} onChange={(e) => setQ(e.target.value)}
          placeholder={s('Search name, email or team', 'دوّر بالاسم أو الإيميل أو الفريق')}
          aria-label={s('Search people', 'دوّر على الناس')} style={{ ...inputStyle(T), flex: 1, minWidth: 180 }}/>
        {needle && shown.length > 0 && (
          <button type="button" onClick={addShown} style={linkStyle(T)}>
            {s(`Tick all ${shown.length}`, `علّم على الـ${fmtNum(shown.length, 'ar')}`)}
          </button>
        )}
      </div>
      <div style={{ fontSize: 11, color: T.textMuted, margin: '6px 0' }} aria-live="polite">
        <span>{s(`${value.length} picked`, `${fmtNum(value.length, 'ar')} متختار`)}</span>
        {value.length > 0 && (
          <> · <button type="button" onClick={() => onChange([])} style={linkStyle(T)}>{s('Clear', 'امسح')}</button></>
        )}
      </div>
      <div role="group" aria-label={s('People', 'الناس')} style={{
        maxHeight: 240, overflowY: 'auto', border: `1px solid ${T.border}`, borderRadius: 10, background: T.panelSunk,
      }}>
        {loading && <div style={{ padding: 12, fontSize: 12, color: T.textMuted }}>{s('Loading people…', 'بنحمّل الناس…')}</div>}
        {error && <div role="alert" style={{ padding: 12, fontSize: 12, color: T.danger }}>{error}</div>}
        {!loading && !error && people.length === 0 && (
          <div style={{ padding: 12, fontSize: 12, color: T.textMuted }}>
            {s('Nobody yet. Invite people first.', 'لسه مفيش حد. ابعت دعوات الأول.')}
          </div>
        )}
        {!loading && !error && people.length > 0 && shown.length === 0 && (
          <div style={{ padding: 12, fontSize: 12, color: T.textMuted }}>{s('No match.', 'مفيش نتيجة.')}</div>
        )}
        {shown.map((p, i) => (
          <label key={p.email} style={{
            display: 'flex', alignItems: 'center', gap: 10, padding: '8px 12px', cursor: 'pointer',
            borderBottom: i < shown.length - 1 ? `1px solid ${T.divider}` : 'none',
            background: picked.has(p.email) ? T.accentSoft : 'transparent',
          }}>
            <input type="checkbox" checked={picked.has(p.email)} onChange={() => toggle(p.email)}/>
            <span style={{ flex: 1, minWidth: 0 }}>
              <span style={{ display: 'block', fontSize: 13, color: T.text, fontWeight: 600 }}>{p.name || p.email}</span>
              <span style={{ display: 'block', fontSize: 11, color: T.textMuted, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>
                {p.name ? p.email : ''}{p.name && p.team ? ' · ' : ''}{p.team || ''}
              </span>
            </span>
            {!p.joined && <Badge theme={T} tone="neutral">{s('Invited', 'متدعي')}</Badge>}
          </label>
        ))}
      </div>
    </div>
  );
}

function linkStyle(T) {
  return {
    background: 'none', border: 'none', padding: 0, cursor: 'pointer', fontFamily: 'inherit',
    fontSize: 11, fontWeight: 600, color: T.accent, textDecoration: 'underline',
  };
}

// "Farida, Yasmin +3" for a list of assigned people.
export function peopleSummary(people = [], lang) {
  const names = people.map((p) => (p.name || p.email || '').split(/\s+/)[0]).filter(Boolean);
  if (names.length <= 3) return names.join(lang === 'ar' ? '، ' : ', ');
  const more = names.length - 3;
  return `${names.slice(0, 3).join(lang === 'ar' ? '، ' : ', ')} +${lang === 'ar' ? fmtNum(more, 'ar') : more}`;
}
