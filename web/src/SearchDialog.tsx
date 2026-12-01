import { useEffect, useId, useRef, useState, type ReactNode } from 'react';
import { useQuery } from '@tanstack/react-query';
import { useNavigate, useRouterState } from '@tanstack/react-router';
import { findFiles, getAuthConfig, getBrowse, getOverview, kindLabel, type DatasetSummary } from './api';
import { commandFor, viewStateOf } from './command';
import { humanBytes } from './format';
import { Icon, type IconName } from './icons';
import { typingIn } from './keys';
import { recentDatasets } from './recent';
import { useSearchable } from './searchable';
import { filterWords, offers, pieces, search, type Mark } from './search';

// Search, the front door (docs/dashboard.md §4.1, roadmap U17): one dialog
// for the whole dashboard, opened from the top bar's search, `/` or Ctrl K.
// It holds what two searches held before (the top bar's list and the Ctrl K
// palette): datasets and models from the one engine (search.ts), the filter
// words as they are typed, and on a dataset's page its releases, tabs,
// items and the actions on the page on screen. Arrows move, Enter opens,
// Escape closes; empty, it offers the way back to what this person uses.

/** A text with the stretches a search matched marked (`<mark>`). */
/** Where `needle` stands in `text` (any case), as the one stretch to mark. */
function markOf(text: string, needle: string): Mark[] {
  const at = text.toLowerCase().indexOf(needle);
  return at < 0 ? [] : [[at, at + needle.length]];
}

export function Marked({ text, marks }: { text: string; marks: Mark[] }) {
  if (marks.length === 0) return <>{text}</>;
  return (
    <>
      {pieces(text, marks).map((p, i) => (p.marked ? <mark key={i}>{p.text}</mark> : <span key={i}>{p.text}</span>))}
    </>
  );
}

type Target = { to: string; params?: Record<string, string>; search?: Record<string, string> };

type Row = {
  key: string;
  icon: IconName;
  /** What the row is, read first: the name (marked) or the place. */
  label: ReactNode;
  /** Its kind in words, part of its accessible name ("v1.0.0 release"). */
  kind: string;
  /** A second line: why it matched, and its facts. */
  facts?: ReactNode;
  /** Where it goes, or what it does (an action, a filter word taken). */
  target?: Target;
  run?: () => Promise<string | void> | string | void;
  /** Copied by the row's copy mark (a mouse's shortcut; never the only way). */
  copy?: string;
};

type Group = { title: string; rows: Row[] };

const tabs = ['overview', 'browse', 'releases', 'health', 'files', 'activity'] as const;
const most = 8;

/** The top bar's way in, and the dialog itself, with its keys. */
export function Search() {
  const path = useRouterState({ select: (s) => s.location.pathname });
  const [open, setOpen] = useState(false);
  const opener = useRef<HTMLElement | null>(null);

  useEffect(() => {
    function onKey(e: KeyboardEvent) {
      const ctrlK = (e.metaKey || e.ctrlKey) && !e.altKey && e.key.toLowerCase() === 'k';
      // `/` on the home page goes to its own search, which filters the cards.
      const slash = e.key === '/' && !typingIn(e) && !e.ctrlKey && !e.metaKey && !e.altKey && path !== '/';
      if (!ctrlK && !slash) return;
      if (ctrlK) {
        e.preventDefault();
        opener.current = document.activeElement as HTMLElement | null;
        setOpen((o) => !o);
        return;
      }
      // A page's own search takes `/` first (Browse's path search): once
      // every handler of this key press has run, open only if none of them
      // put the cursor in a field.
      const before = document.activeElement as HTMLElement | null;
      // A task, not a microtask: those run between one listener and the next.
      setTimeout(() => {
        const now = document.activeElement as HTMLElement | null;
        if (now && now !== before && (now.tagName === 'INPUT' || now.tagName === 'TEXTAREA' || now.isContentEditable)) return;
        opener.current = before;
        setOpen(true);
      }, 0);
      if (!e.defaultPrevented) e.preventDefault();
    }
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [path]);

  const close = () => {
    setOpen(false);
    // Back to what opened it, as a dialog should.
    requestAnimationFrame(() => opener.current?.focus?.());
  };

  return (
    <>
      {path !== '/' && (
        <button
          type="button"
          className="topbar-search"
          aria-haspopup="dialog"
          // Named in full: on a phone its words are hidden, the icon alone.
          aria-label="Search datasets and models"
          aria-keyshortcuts="/ Control+K"
          onClick={(e) => {
            opener.current = e.currentTarget;
            setOpen(true);
          }}
        >
          <Icon name="search" />
          <span className="topbar-search-words">Search datasets and models</span>
          <kbd className="topbar-search-key" aria-hidden="true">
            /
          </kbd>
        </button>
      )}
      {open && <SearchDialog onClose={close} />}
    </>
  );
}

function SearchDialog({ onClose }: { onClose: () => void }) {
  const navigate = useNavigate();
  const location = useRouterState({ select: (s) => s.location });
  const dialog = useRef<HTMLDialogElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const listId = useId();
  const [q, setQ] = useState('');
  const [active, setActive] = useState(0);
  // What an action did, said for a moment before the dialog closes.
  const [done, setDone] = useState<string | null>(null);
  const [copied, setCopied] = useState<string | null>(null);

  // A modal dialog: the page behind it is inert, so focus stays inside.
  useEffect(() => {
    const d = dialog.current;
    if (d && !d.open) d.showModal();
    input.current?.focus();
  }, []);

  const searchable = useSearchable(true);
  const all = searchable.datasets;

  // The dataset on screen, and the version it shows.
  const name = location.pathname.startsWith('/d/') ? decodeURIComponent(location.pathname.slice(3)) : null;
  const here = location.search as Record<string, string | undefined>;
  const overview = useQuery({
    queryKey: ['overview', name, here.release ?? null, here.commit ?? null, here.branch ?? null],
    queryFn: () => getOverview(name!, here.release, here.commit, here.branch),
    enabled: name !== null,
  });
  const needle = q.trim().toLowerCase();
  const commit = overview.data?.pinned_commit ?? null;
  // Whether this server lets other pages of its site frame an embed view.
  const config = useQuery({ queryKey: ['auth-config'], queryFn: getAuthConfig, staleTime: Infinity });
  const items = useQuery({
    queryKey: ['palette-items', name, commit, needle],
    queryFn: () => getBrowse(name!, commit!, { q: needle, limit: 6, facets: false }),
    enabled: name !== null && commit !== null && needle.length >= 2,
  });

  // Files by their path, across datasets: asked once the typing pauses,
  // from three characters (the server reads only what it already keeps).
  const [fileNeedle, setFileNeedle] = useState('');
  useEffect(() => {
    const t = setTimeout(() => setFileNeedle(needle.length >= 3 && !needle.includes(':') ? needle : ''), 250);
    return () => clearTimeout(t);
  }, [needle]);
  const files = useQuery({
    queryKey: ['find-files', fileNeedle],
    queryFn: () => findFiles(fileNeedle),
    enabled: fileNeedle !== '',
    staleTime: 30_000,
  });

  const pin: Record<string, string> = {};
  for (const k of ['branch', 'release', 'commit'] as const) if (here[k]) pin[k] = here[k]!;
  const matches = (text: string) => needle === '' || text.toLowerCase().includes(needle);
  const host = window.location.hostname;
  const groups: Group[] = [];

  // Filter words being typed: what each could be, and how many it leaves.
  const offered = needle === '' ? [] : offers(all, q);
  if (offered.length > 0)
    groups.push({
      title: 'Filters',
      rows: offered.map((o) => ({
        key: `f:${o.text}`,
        icon: 'filter',
        label: <span className="data">{o.text}</span>,
        kind: 'filter',
        facts: o.count !== undefined ? `${o.count.toLocaleString()} ${o.count === 1 ? 'match' : 'matches'}` : o.says,
        run: () => {
          const tokens = q.split(/\s+/);
          tokens[tokens.length - 1] = o.text;
          setQ(o.text.endsWith(':') ? tokens.join(' ') : `${tokens.join(' ')} `);
          setActive(0);
          input.current?.focus();
          return 'stay';
        },
      })),
    });

  // On a dataset's page: the actions on the page on screen, then its
  // releases, tabs and items.
  if (name && overview.data) {
    const o = overview.data;
    const actions: Row[] = [];
    const state = viewStateOf(o, here);
    const shown = commandFor(o, state, host);
    if (!here.release && !here.commit && o.pinned_commit) {
      const label = state.pinned ? `Pin the page to ${state.pinned}` : `Pin the page to commit ${o.pinned_commit.slice(0, 8)}`;
      if (matches(label) || matches('pin'))
        actions.push({
          key: 'a:pin',
          icon: 'releases',
          label,
          kind: 'action',
          target: { to: '/d/$', params: { _splat: name }, search: { ...stringSearch(here), ...(state.pinned ? { release: state.pinned } : { commit: o.pinned_commit }) } },
        });
    }
    const releases = o.commits.filter((c) => c.release);
    const at = releases.findIndex((c) => c.release === state.pinned);
    if (at >= 0 && at + 1 < releases.length) {
      const label = `Compare ${releases[at + 1].release} with ${releases[at].release}`;
      if (matches(label) || matches('compare'))
        actions.push({
          key: 'a:compare',
          icon: 'changed',
          label,
          kind: 'action',
          target: { to: '/d/$', params: { _splat: name }, search: { ...pin, view: 'releases', a: releases[at + 1].release!, b: releases[at].release! } },
        });
    }
    if (shown && matches('copy the command for this view'))
      actions.push({ key: 'a:command', icon: 'terminal', label: 'Copy the command for this view', kind: 'action', run: () => copyText(shown.command, 'Command copied') });
    if (matches('copy a link to this view'))
      actions.push({ key: 'a:link', icon: 'copy', label: 'Copy a link to this view', kind: 'action', run: () => copyText(window.location.href, 'Link copied') });
    // Browse at this version, for a page of the same site to frame (a
    // wiki's); never a restricted dataset's, which is shown in cid alone.
    if (config.data?.embed && !o.restricted && matches('copy the embed code')) {
      const version: Record<string, string> = state.pinned ? { release: state.pinned } : o.pinned_commit ? { commit: o.pinned_commit } : {};
      const src = `${window.location.origin}/embed/d/${name}?${new URLSearchParams(version)}`;
      const title = `${name}${state.pinned ? ` ${state.pinned}` : ''} in cid`;
      actions.push({
        key: 'a:embed',
        icon: 'browse',
        label: 'Copy the embed code',
        kind: 'action',
        run: () => copyText(`<iframe src="${src}" title="${title}" width="100%" height="640" style="border:0" loading="lazy"></iframe>`, 'Embed code copied'),
      });
    }

    const inside: Row[] = [];
    for (const c of o.commits)
      if (c.release && needle !== '' && matches(c.release))
        inside.push({ key: `r:${c.release}`, icon: 'releases', label: <span className="data">{c.release}</span>, kind: 'release', facts: c.message, target: { to: '/d/$', params: { _splat: name }, search: { release: c.release } } });
    for (const t of tabs)
      if (matches(t))
        inside.push({ key: `t:${t}`, icon: tabIcon[t], label: t, kind: 'tab', target: { to: '/d/$', params: { _splat: name }, search: { ...pin, view: t } } });
    for (const it of items.data?.items ?? [])
      inside.push({ key: `i:${it.path}`, icon: 'file', label: <span className="data">{it.path}</span>, kind: 'item', facts: humanBytes(it.size), target: { to: '/d/$', params: { _splat: name }, search: { ...pin, view: 'browse', item: it.path } } });

    // With words, what is in this dataset comes first; without, its tabs
    // wait below the way back to other datasets.
    if (needle !== '') {
      if (inside.length > 0) groups.push({ title: `In ${name}`, rows: inside });
      if (actions.length > 0) groups.push({ title: 'Actions', rows: actions });
    } else {
      if (actions.length > 0) groups.push({ title: 'Actions', rows: actions });
    }
  }

  // Datasets and models, best match first; without words, the way back.
  const datasetRow = (d: DatasetSummary, marks: Mark[] = [], why: string[] = []): Row => ({
    key: `d:${d.name}`,
    icon: d.kind,
    label: (
      <span className="data">
        <Marked text={d.name} marks={marks} />
      </span>
    ),
    kind: d.kind === 'model' ? 'model' : 'dataset',
    facts: (
      <>
        {why.length > 0 && <span className="search-why">{why.join(' · ')} · </span>}
        {kindLabel(d.kind)} · {d.items.toLocaleString()} {d.items === 1 ? 'item' : 'items'} · {humanBytes(d.bytes)}
        {d.latest_release ? ` · ${d.latest_release}` : ''}
      </>
    ),
    target: { to: '/d/$', params: { _splat: d.name } },
    copy: `cid clone cid@${host}:${d.name}`,
  });
  let total = 0;
  if (needle !== '') {
    const hits = search(all, q);
    total = hits.length;
    const top = hits.slice(0, most);
    const sets = top.filter((h) => h.dataset.kind !== 'model');
    const models = top.filter((h) => h.dataset.kind === 'model');
    if (sets.length > 0) groups.push({ title: 'Datasets', rows: sets.map((h) => datasetRow(h.dataset, h.marks, h.why)) });
    if (models.length > 0) groups.push({ title: 'Models', rows: models.map((h) => datasetRow(h.dataset, h.marks, h.why)) });
    // Groups: the folders of the paths, as a host lists its organisations.
    const folders = new Map<string, number>();
    for (const d of all) {
      const parts = d.name.split('/').slice(0, -1);
      parts.forEach((_, i) => {
        const g = parts.slice(0, i + 1).join('/');
        if (g.toLowerCase().includes(needle)) folders.set(g, (folders.get(g) ?? 0) + 1);
      });
    }
    const groupRows = [...folders].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0])).slice(0, 4);
    if (groupRows.length > 0)
      groups.push({
        title: 'Groups',
        rows: groupRows.map(([g, n]) => ({
          key: `g:${g}`,
          icon: 'folder' as const,
          label: <span className="data">{g}/</span>,
          kind: 'group',
          facts: `${n.toLocaleString()} ${n === 1 ? 'dataset' : 'datasets'}`,
          target: { to: '/', search: { group: g } },
        })),
      });
  } else {
    const byName = new Map(all.map((d) => [d.name, d]));
    const starred = all.filter((d) => d.starred).slice(0, most);
    const recent = recentDatasets()
      .map((n) => byName.get(n))
      .filter((d): d is DatasetSummary => d !== undefined && !d.starred)
      .slice(0, most - starred.length);
    if (starred.length > 0) groups.push({ title: 'Starred', rows: starred.map((d) => datasetRow(d)) });
    if (recent.length > 0) groups.push({ title: 'Recently viewed', rows: recent.map((d) => datasetRow(d)) });
  }
  // Files, by their path, in any dataset (its Files tab, at their folder).
  if (fileNeedle !== '' && fileNeedle === needle && files.data && files.data.files.length > 0) {
    const fd = files.data;
    groups.push({
      title: fd.not_searched > 0 ? `Files (in ${fd.searched} of ${fd.searched + fd.not_searched} datasets)` : 'Files',
      rows: fd.files.slice(0, most).map((f) => {
        const slash = f.path.lastIndexOf('/');
        return {
          key: `file:${f.dataset}:${f.path}`,
          icon: 'file' as const,
          label: (
            <span className="data">
              <Marked text={f.path} marks={markOf(f.path, needle)} />
            </span>
          ),
          kind: 'file',
          facts: (
            <>
              {f.dataset} · {humanBytes(f.size)}
            </>
          ),
          target: { to: '/d/$', params: { _splat: f.dataset }, search: { view: 'files', ...(slash > 0 ? { dir: f.path.slice(0, slash) } : {}) } },
        };
      }),
    });
  }
  // The pages of the dashboard itself.
  const pages: Row[] = [];
  for (const [label, to, icon] of [
    ['all datasets', '/', 'browse'],
    ['SSH keys', '/keys', 'restricted'],
    ['tokens', '/tokens', 'terminal'],
  ] as const)
    if (matches(label)) pages.push({ key: `p:${to}`, icon, label, kind: 'page', target: { to } });
  if (pages.length > 0) groups.push({ title: 'Pages', rows: pages });

  const flat = groups.flatMap((g) => g.rows);
  const at = Math.min(active, Math.max(0, flat.length - 1));

  const go = (r: Row | undefined) => {
    if (!r) return;
    if (r.run) {
      void Promise.resolve(r.run()).then((said) => {
        if (said === 'stay') return;
        if (!said) return onClose();
        setDone(said);
        setTimeout(onClose, 900);
      });
      return;
    }
    onClose();
    void navigate(r.target as Parameters<typeof navigate>[0]);
  };
  const everything = () => {
    onClose();
    void navigate({ to: '/', search: needle === '' ? {} : { q: q.trim() } });
  };

  // The selected row kept in view as the arrows move.
  useEffect(() => {
    document.getElementById(`${listId}-${at}`)?.scrollIntoView({ block: 'nearest' });
  }, [at, listId]);

  // Quick actions along the top, for a mouse: the same as the rows below.
  const chips: { label: string; icon: IconName; act: () => void }[] = [];
  if (name && overview.data) {
    const o = overview.data;
    const shown = commandFor(o, viewStateOf(o, here), host);
    if (shown) chips.push({ label: 'Copy the command', icon: 'terminal', act: () => go({ key: 'c', icon: 'terminal', label: '', kind: '', run: () => copyText(shown.command, 'Command copied') }) });
    chips.push({ label: 'Copy the link', icon: 'copy', act: () => go({ key: 'l', icon: 'copy', label: '', kind: '', run: () => copyText(window.location.href, 'Link copied') }) });
  }
  chips.push({ label: 'All datasets', icon: 'browse', act: () => go({ key: 'h', icon: 'browse', label: '', kind: '', target: { to: '/' } }) });
  chips.push({ label: 'SSH keys', icon: 'restricted', act: () => go({ key: 'k', icon: 'restricted', label: '', kind: '', target: { to: '/keys' } }) });
  chips.push({ label: 'Tokens', icon: 'terminal', act: () => go({ key: 't', icon: 'terminal', label: '', kind: '', target: { to: '/tokens' } }) });

  let index = -1;
  return (
    <dialog
      ref={dialog}
      className="search-dialog panel"
      aria-label="Search"
      onCancel={(e) => {
        e.preventDefault();
        onClose();
      }}
      // A press on the backdrop (the dialog's own box, outside its panel).
      onMouseDown={(e) => {
        if (e.target === dialog.current) onClose();
      }}
    >
      <div className="search-dialog-head">
        <Icon name="search" />
        <input
          ref={input}
          role="combobox"
          aria-expanded={flat.length > 0}
          aria-controls={listId}
          aria-activedescendant={flat.length > 0 ? `${listId}-${at}` : undefined}
          aria-autocomplete="list"
          aria-label="Search datasets"
          placeholder={name ? `Search datasets and models, or in ${name.slice(name.lastIndexOf('/') + 1)}…` : 'Search datasets and models…'}
          autoComplete="off"
          spellCheck={false}
          value={q}
          onChange={(e) => {
            setQ(e.target.value);
            setActive(0);
          }}
          onKeyDown={(e) => {
            if (e.key === 'ArrowDown') {
              e.preventDefault();
              setActive((a) => Math.min(a + 1, flat.length - 1));
            } else if (e.key === 'ArrowUp') {
              e.preventDefault();
              setActive((a) => Math.max(a - 1, 0));
            } else if (e.key === 'Enter') {
              e.preventDefault();
              if (flat.length > 0) go(flat[at]);
              else if (needle !== '') everything();
            }
          }}
        />
        <kbd className="search-dialog-esc" aria-hidden="true">
          esc
        </kbd>
      </div>

      {needle === '' && (
        <div className="search-chips" role="group" aria-label="Quick actions">
          {chips.map((c) => (
            <button key={c.label} type="button" className="search-chip" onClick={c.act}>
              <Icon name={c.icon} /> {c.label}
            </button>
          ))}
        </div>
      )}

      <p className="quiet search-done" role="status">
        {done}
      </p>

      <div id={listId} role="listbox" aria-label="Search results" className="search-list">
        {groups.map((g) => (
          <div key={g.title} role="group" aria-label={g.title} className="search-section">
            <p className="search-group" aria-hidden="true">
              <span className="data">{g.title}</span>
            </p>
            {g.rows.map((r) => {
              index += 1;
              const i = index;
              return (
                <div
                  key={r.key}
                  id={`${listId}-${i}`}
                  role="option"
                  aria-selected={i === at}
                  className={i === at ? 'search-hit on' : 'search-hit'}
                  onMouseEnter={() => setActive(i)}
                  // Before the input loses focus.
                  onMouseDown={(e) => {
                    e.preventDefault();
                    go(r);
                  }}
                >
                  <Icon name={r.icon} />
                  <span className="search-hit-main">
                    <span className="search-hit-name">
                      {r.label} <span className="visually-hidden">{r.kind}</span>
                    </span>
                    {r.facts && <span className="quiet search-hit-facts">{r.facts}</span>}
                  </span>
                  <span className="quiet search-hit-kind" aria-hidden="true">
                    {r.kind}
                  </span>
                  {r.copy && (
                    // A mouse's shortcut to the clone command; the keyboard
                    // has "Use this" on the dataset's page.
                    <span
                      className="search-hit-copy"
                      aria-hidden="true"
                      title={`Copy: ${r.copy}`}
                      onMouseDown={(e) => {
                        e.preventDefault();
                        e.stopPropagation();
                        void copyText(r.copy!, 'Copied').then(() => {
                          setCopied(r.key);
                          setTimeout(() => setCopied(null), 1400);
                        });
                      }}
                    >
                      <Icon name={copied === r.key ? 'pass' : 'copy'} />
                    </span>
                  )}
                </div>
              );
            })}
          </div>
        ))}
        {flat.length === 0 && (
          <p className="quiet search-none">
            {searchable.pending
              ? 'Looking…'
              : `Nothing matches. Search looks at names and descriptions, classes, file types, owners and releases; narrow with ${Object.keys(filterWords)
                  .slice(0, 5)
                  .map((k) => `${k}:`)
                  .join(' ')}`}
          </p>
        )}
      </div>

      <div className="search-foot">
        <span className="quiet" aria-hidden="true">
          <kbd>↑</kbd>
          <kbd>↓</kbd> move <kbd>↵</kbd> open <kbd>esc</kbd> close
        </span>
        {needle !== '' && (
          <button type="button" className="filter-clear" onClick={everything}>
            {total > 0 ? `All ${total.toLocaleString()} ${total === 1 ? 'result' : 'results'} on the home page` : 'Search on the home page'}
          </button>
        )}
      </div>
    </dialog>
  );
}

const tabIcon: Record<(typeof tabs)[number], IconName> = {
  overview: 'overview',
  browse: 'browse',
  releases: 'releases',
  health: 'health',
  files: 'crate',
  activity: 'activity',
};

/** Copies text; says what it did, or that the browser would not. */
async function copyText(text: string, said: string): Promise<string> {
  try {
    await navigator.clipboard.writeText(text);
    return said;
  } catch {
    return 'The browser did not allow copying here';
  }
}

/** The URL's search as strings, for a link that keeps it. */
function stringSearch(search: Record<string, string | undefined>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(search)) if (v !== undefined) out[k] = String(v);
  return out;
}
