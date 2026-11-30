import { useEffect, useRef, useState } from 'react';
import { createPortal } from 'react-dom';
import { useMutation, useQueries, useQuery, useQueryClient } from '@tanstack/react-query';
import { Link, useNavigate, useSearch } from '@tanstack/react-router';
import { ApiError, getMe, getMosaics, kindLabel, listDatasets, setStar, type DatasetSummary } from '../api';
import { humanBytes } from '../format';
import { Thumb } from '../Thumb';
import { Airship } from '../Airship';
import { HomeSkeleton } from '../Skeleton';
import { recentDatasets } from '../recent';
import { useSearchable } from '../searchable';
import { HomeSidebar } from '../HomeSidebar';
import { facetKeys, facetTitle, matching, valueLabel, type HomeSearch } from '../homeFilter';
import { typingIn } from '../keys';
import { Marked } from '../SearchDialog';
import { lift, search as findAll } from '../search';
import { Icon } from '../icons';
import { TypeIcon } from '../TypeTile';
import { Welcome } from '../Welcome';
import { useTopbarSlot } from '../topbar';

// Datasets home (docs/dashboard.md §4.1): the fleet. A sky with the search
// in it, then a card per dataset, led by a mosaic of real previews (or type
// tiles for data that is not visual), with the kind, file types, size,
// newest release and last activity; or the same as compact rows (List).
// Beside them, a sidebar: the way back to starred and recent datasets,
// the path tree, and each filter as a list with its counts (roadmap U12).
// Search, filters, the sort and the layout live in the URL, like Browse's.
export function Home() {
  const search = useSearch({ strict: false }) as HomeSearch;
  const navigate = useNavigate();
  const query = useQuery({ queryKey: ['datasets'], queryFn: listDatasets });
  // The words search reads come once the search box is used, or at once
  // when the page opens with a search in its address.
  const [searching, setSearching] = useState(false);
  const searchable = useSearchable(searching || Boolean(search.q));
  const me = useQuery({ queryKey: ['me'], queryFn: getMe });
  const person = me.data?.via !== undefined && me.data.via !== 'token';
  const client = useQueryClient();
  const toggleStar = useMutation({
    mutationFn: ({ name, on }: { name: string; on: boolean }) => setStar(name, on),
    onSuccess: () => client.invalidateQueries({ queryKey: ['datasets'] }),
  });

  const setSearch = (patch: Partial<HomeSearch>) =>
    void navigate({ to: '/', search: (old: Record<string, unknown>) => ({ ...old, ...patch }) });

  // The search box commits after a pause: one history entry per word.
  const [typed, setTyped] = useState(search.q ?? '');
  // The URL moved under the box (back button, a pasted link): follow it.
  // Adjusted during render, React's pattern for state derived from props.
  const [seenQ, setSeenQ] = useState(search.q);
  if (search.q !== seenQ) {
    setSeenQ(search.q);
    setTyped(search.q ?? '');
  }
  useEffect(() => {
    if (typed === (search.q ?? '')) return;
    // A filter word the sidebar has a control for (`kind:model`) becomes
    // that filter, shown as its chip; the rest stays the search. Only once
    // the word is whole: a space after it, or the search left alone a while.
    const timer = setTimeout(() => {
      const lifted = lift(typed);
      const whole = /\s$/.test(typed) || Object.keys(lifted.filters).length === 0;
      if (!whole) return setSearch({ q: typed === '' ? undefined : typed });
      setSearch({ q: lifted.q, ...lifted.filters });
    }, 250);
    return () => clearTimeout(timer);
  });

  // How many cards are drawn; back to one page whenever what is asked changes.
  const asked = JSON.stringify({ ...search, layout: undefined });
  const [limit, setLimit] = useState(cards_a_page);
  const [limitFor, setLimitFor] = useState(asked);
  if (limitFor !== asked) {
    setLimitFor(asked);
    setLimit(cards_a_page);
  }
  const moreRef = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    const el = moreRef.current;
    if (!el) return;
    const seen = new IntersectionObserver((entries) => {
      if (entries.some((e) => e.isIntersecting)) setLimit((l) => l + cards_a_page);
    }, { rootMargin: '1200px' });
    seen.observe(el);
    return () => seen.disconnect();
  });

  // `/` goes to the search and `f` to the first filter, as in Browse.
  const searchRef = useRef<HTMLInputElement>(null);
  // Where the search goes: the top bar's place for it.
  const topbarSlot = useTopbarSlot();
  // A link that came with filter words in its search (the top bar's box
  // sends them as typed): they become the sidebar's filters here too,
  // unless someone is typing in the box right now.
  useEffect(() => {
    if (document.activeElement === searchRef.current) return;
    const lifted = lift(search.q);
    if (Object.keys(lifted.filters).length === 0) return;
    void navigate({ to: '/', search: (old: Record<string, unknown>) => ({ ...old, q: lifted.q, ...lifted.filters }), replace: true });
  }, [search.q, navigate]);
  const sideRef = useRef<HTMLElement>(null);
  // On a narrow screen the sidebar is folded under a button.
  const [filtersOpen, setFiltersOpen] = useState(false);
  useEffect(() => {
    function onKey(e: KeyboardEvent) {
      if (typingIn(e) || e.ctrlKey || e.metaKey || e.altKey) return;
      if (e.key === '/') {
        e.preventDefault();
        searchRef.current?.focus();
      } else if (e.key === 'f') {
        e.preventDefault();
        setFiltersOpen(true);
        // After the fold opens, when it was shut.
        requestAnimationFrame(() => sideRef.current?.querySelector<HTMLElement>('.side-value:not(:disabled)')?.focus());
      }
    }
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  // Everything below is worked out before the early answers (loading, an
  // error, no datasets), because the cards' thumbnails are asked for by a
  // hook, and a hook runs on every draw.
  const datasets = searchable.words ? searchable.datasets : (query.data?.datasets ?? []);
  // With words in the search, the best match comes first unless a sort is
  // asked for, and each card says what matched (search.ts).
  // Asked of the whole listing, then narrowed: what counts as a typo must
  // not depend on which filters are on.
  const kept = new Set(matching(datasets, search).map((d) => d.name));
  const found = new Map(findAll(datasets, search.q).filter((h) => kept.has(h.dataset.name)).map((h) => [h.dataset.name, h]));
  const ranked = [...found.values()].map((h) => h.dataset);
  const every = search.q && search.sort === undefined ? ranked : sorted(ranked, search.sort);
  // A page of cards at a time: a server with a thousand datasets is not a
  // thousand cards drawn before the first can be read. More come as the
  // end nears, or at a press.
  const shown = every.slice(0, limit);
  // The thumbnails of the cards drawn, a page of names a request: the
  // listing carries none (they were most of its bytes at a thousand
  // datasets). Links live fifteen minutes; asked again before that.
  // Every drawn card is asked for: its purpose comes with its pictures.
  const withPictures = shown.map((d) => d.name);
  const pages: string[][] = [];
  for (let i = 0; i < withPictures.length; i += cards_a_page) pages.push(withPictures.slice(i, i + cards_a_page));
  const mosaics = useQueries({
    queries: pages.map((names) => ({
      queryKey: ['mosaics', names.join('\n')],
      queryFn: () => getMosaics(names),
      staleTime: 10 * 60_000,
    })),
  });
  const thumbs = new Map<string, DatasetSummary['mosaic']>();
  // A drawn card's purpose comes with its pictures (the listing has none).
  const abouts = new Map<string, string>();
  mosaics.forEach((m, i) => {
    // An answer that could not be had draws the card without pictures.
    if (m.data)
      for (const name of pages[i]) {
        const got = m.data.get(name);
        thumbs.set(name, got?.mosaic ?? []);
        if (got?.about) abouts.set(name, got.about);
      }
    else if (m.isError) for (const name of pages[i]) thumbs.set(name, []);
  });
  const why = (d: DatasetSummary) => {
    const reasons = found.get(d.name)?.why ?? [];
    return reasons.length > 0 && <span className="search-why data"> · matches {reasons.join(', ')}</span>;
  };
  const on = facetKeys.filter((k) => search[k] !== undefined);
  const filtered = Boolean(search.q) || on.length > 0;
  const none = Object.fromEntries(facetKeys.map((k) => [k, undefined])) as Partial<HomeSearch>;
  const byName = new Map(datasets.map((d) => [d.name, d]));
  const recent = recentDatasets().filter((n) => byName.has(n));
  const starred = datasets.filter((d) => d.starred).map((d) => d.name);
  const list = search.layout === 'list';

  if (query.isPending) return <HomeSkeleton />;
  if (query.isError) {
    const err = query.error;
    return (
      <div className="panel notice" role="alert">
        <p>{err instanceof ApiError ? err.message : 'The server did not answer.'}</p>
        {err instanceof ApiError && err.next && <p className="quiet">{err.next}</p>}
      </div>
    );
  }

  if (datasets.length === 0) {
    return (
      <Welcome />
    );
  }

  const star = (d: DatasetSummary) =>
    person && (
      <button
        className={d.starred ? 'star star--on' : 'star'}
        aria-pressed={d.starred}
        aria-label={d.starred ? `Unstar ${d.name}` : `Star ${d.name}`}
        onClick={() => toggleStar.mutate({ name: d.name, on: !d.starred })}
      >
        <Icon name="star" />
      </button>
    );

  // The search sits in the top bar, where every other page has its way
  // into search; it filters these cards as it is typed in.
  const searchBox = (
    <label className="topbar-search topbar-search--home">
      <Icon name="search" />
      <input
        type="search"
        className="home-search"
        onFocus={() => setSearching(true)}
        placeholder="Search datasets, classes, types…"
        aria-label="Search datasets"
        title="Names, descriptions, classes, file types, owners and releases; narrow with kind: type: class: owner: group: health:"
        ref={searchRef}
        value={typed}
        onChange={(e) => setTyped(e.target.value)}
      />
      <kbd className="topbar-search-key" aria-hidden="true">
        /
      </kbd>
    </label>
  );

  return (
    <div className="home">
      {topbarSlot && createPortal(searchBox, topbarSlot)}
      <header className="home-head">
        <h1>Datasets</h1>
        {filtered && (
          <p className="home-count" aria-live="polite">
            {every.length} of {datasets.length}
          </p>
        )}
      </header>

      <div className="home-body">
        <button
          className="home-filters-toggle"
          aria-expanded={filtersOpen}
          aria-controls="home-side"
          onClick={() => setFiltersOpen((o) => !o)}
        >
          <Icon name="filter" /> Filters{on.length > 0 ? ` (${on.length} on)` : ''}
        </button>
        <aside id="home-side" ref={sideRef} className={filtersOpen ? 'home-side home-side--open' : 'home-side'} aria-label="Filter datasets">
          <HomeSidebar datasets={datasets} search={search} starred={starred} recent={recent} onPick={setSearch} />
        </aside>

        <div className="home-main">
          <div className="home-bar">
            {/* What is on, each with its own way off. */}
            {on.map((k) => (
              <button
                key={k}
                className="chip home-on"
                aria-label={`Remove the filter ${facetTitle[k]}: ${valueLabel(k, search[k]!)}`}
                onClick={() => setSearch({ [k]: undefined })}
              >
                <span className="quiet">{facetTitle[k].toLowerCase()}</span> {valueLabel(k, search[k]!)}
                <Icon name="fail" size="0.9em" />
              </button>
            ))}
            {filtered && (
              <button className="filter-clear" onClick={() => setSearch({ q: undefined, ...none })}>
                Clear filters
              </button>
            )}
            <label className="facet home-sort">
              <span className="facet-label" aria-hidden="true">
                sort
              </span>
              <select
                aria-label="Sort datasets"
                value={search.sort ?? 'pushed'}
                onChange={(e) => setSearch({ sort: e.target.value === 'pushed' ? undefined : (e.target.value as HomeSearch['sort']) })}
              >
                <option value="pushed">{search.q ? 'best match' : 'newest push'}</option>
                <option value="name">name</option>
                <option value="size">size</option>
                <option value="items">items</option>
                <option value="reads">most read</option>
              </select>
            </label>
            <div className="format-picker home-layout" role="radiogroup" aria-label="Layout">
              {(['cards', 'list'] as const).map((m) => (
                <button
                  key={m}
                  role="radio"
                  aria-checked={(m === 'list') === list}
                  className={(m === 'list') === list ? 'format on' : 'format'}
                  onClick={() => setSearch({ layout: m === 'list' ? 'list' : undefined })}
                >
                  {m}
                </button>
              ))}
            </div>
          </div>

          {every.length === 0 ? (
            <div className="empty blueprint">
              <h2>No dataset matches</h2>
              <p className="quiet">Search looks at names, classes, file types and owners. Clear the filters to see every dataset.</p>
            </div>
          ) : list ? (
            <ul className="manifest">
              {shown.map((d) => (
                <li key={d.name} className="manifest-row panel">
                  <Mosaic dataset={d} thumbs={thumbs.get(d.name)} />
                  <div className="manifest-main">
                    <Link to="/d/$" params={{ _splat: d.name }} className="data manifest-name">
                      <Marked text={d.name} marks={found.get(d.name)?.marks ?? []} />
                    </Link>
                    <span className="manifest-kind">
                      <Icon name={d.kind} /> {kindLabel(d.kind)}
                    </span>
                    {d.restricted && <span className="chip restricted-badge">restricted</span>}
                    {d.owners.length > 0 && <span className="quiet manifest-owners">owned by {d.owners.join(', ')}</span>}
                    {why(d)}
                    <p className="manifest-facts quiet data">
                      <Facts d={d} />
                    </p>
                  </div>
                  <div className="manifest-side">
                    {star(d)}
                    <Release d={d} />
                  </div>
                </li>
              ))}
            </ul>
          ) : (
            <ul className="ds-cards">
              {shown.map((d) => (
                <li key={d.name} className="ds-card panel">
                  <Mosaic dataset={d} thumbs={thumbs.get(d.name)} />
                  <div className="ds-card-body">
                    <div className="ds-card-title">
                      {/* The whole card is the link's target area (::after). */}
                      <Link to="/d/$" params={{ _splat: d.name }} className="ds-card-link data">
                        <Marked text={d.name} marks={found.get(d.name)?.marks ?? []} />
                      </Link>
                      {star(d)}
                    </div>
                    <p className="ds-card-kind">
                      <Icon name={d.kind} /> {kindLabel(d.kind)}
                      {d.restricted && <span className="chip restricted-badge">restricted</span>}
                      {d.owners.length > 0 && <span className="quiet"> · owned by {d.owners.join(', ')}</span>}
                      {why(d)}
                    </p>
                    {(d.about ?? abouts.get(d.name)) && <p className="ds-card-about">{d.about ?? abouts.get(d.name)}</p>}
                    <p className="ds-card-facts data">
                      <Facts d={d} />
                    </p>
                    <div className="ds-card-foot">
                      <Release d={d} />
                    </div>
                  </div>
                </li>
              ))}
            </ul>
          )}
          {every.length > shown.length && (
            <p className="home-more quiet" ref={moreRef}>
              {shown.length.toLocaleString()} of {every.length.toLocaleString()} shown.{' '}
              <button className="filter-clear" onClick={() => setLimit((l) => l + cards_a_page)}>
                Show more
              </button>
            </p>
          )}
        </div>
      </div>
      <HomeSky />
    </div>
  );
}

/** The sky at the foot of the screen, flown into as the page scrolls: how
 *  far down, 0 to 1, is `--rise`, which the clouds and the airship follow
 *  (app.css, .home-sky). Written once a frame at most, as a style on the
 *  element, so scrolling never re-renders the page. */
export function HomeSky() {
  const sky = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const el = sky.current;
    if (!el || window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    let frame = 0;
    const update = () => {
      frame = 0;
      const room = document.documentElement.scrollHeight - window.innerHeight;
      const rise = room > 0 ? Math.min(1, Math.max(0, window.scrollY / room)) : 0;
      el.style.setProperty('--rise', rise.toFixed(3));
    };
    const onScroll = () => {
      if (!frame) frame = requestAnimationFrame(update);
    };
    update();
    window.addEventListener('scroll', onScroll, { passive: true });
    window.addEventListener('resize', onScroll, { passive: true });
    return () => {
      window.removeEventListener('scroll', onScroll);
      window.removeEventListener('resize', onScroll);
      if (frame) cancelAnimationFrame(frame);
    };
  }, []);
  return (
    <div className="home-sky" ref={sky} aria-hidden="true">
      <div className="home-sky-air" />
      <div className="home-cloud home-cloud--far" />
      <div className="home-cloud home-cloud--mid" />
      <div className="home-cloud home-cloud--near" />
      <Airship className="home-airship" />
    </div>
  );
}

/** Cards drawn at a time (three or four rows of a wide screen, many times over). */
const cards_a_page = 60;

/** Newest push first unless asked otherwise; a name settles every tie, so
 * the order never depends on the server's. */
function sorted(datasets: DatasetSummary[], sort: HomeSearch['sort']): DatasetSummary[] {
  const by = (d: DatasetSummary) => (sort === 'size' ? d.bytes : sort === 'items' ? d.items : sort === 'reads' ? d.reads_30d : 0);
  return [...datasets].sort((a, b) => {
    if (sort === 'name') return a.name.localeCompare(b.name);
    if (sort === undefined) return (b.last_push ?? '').localeCompare(a.last_push ?? '') || a.name.localeCompare(b.name);
    return by(b) - by(a) || a.name.localeCompare(b.name);
  });
}

function Facts({ d }: { d: DatasetSummary }) {
  return (
    <>
      {d.items.toLocaleString()} {d.items === 1 ? 'item' : 'items'} · {humanBytes(d.bytes)}
      {d.types.length > 0 && <> · {d.types.slice(0, 4).map((t) => t.ext).join(' ')}</>}
      {d.classes.length > 0 && (
        <> · {d.classes.length} {d.classes.length === 1 ? 'class' : 'classes'}</>
      )}
    </>
  );
}

function Release({ d }: { d: DatasetSummary }) {
  return (
    <>
      {d.latest_release ? (
        <span className="release-tag">{d.latest_release}</span>
      ) : (
        <span className="quiet">no releases yet</span>
      )}
      {d.last_push && <span className="quiet data">{d.last_push.slice(0, 10)}</span>}
      {d.reads_30d > 0 && (
        // How much it is used: clones, pulls and checkouts, never by whom.
        <span
          className="quiet data ds-card-reads"
          title={`Cloned, pulled or checked out ${d.reads_30d.toLocaleString()} ${d.reads_30d === 1 ? 'time' : 'times'} in the last 30 days`}
        >
          <Icon name="download" /> {d.reads_30d.toLocaleString()}
          <span className="visually-hidden"> {d.reads_30d === 1 ? 'read' : 'reads'} in the last 30 days</span>
        </span>
      )}
      <HealthMark d={d} />
    </>
  );
}

// The head's checks, as an icon and words (never colour alone), a link to
// the Health tab; nothing until the server has kept them.
function HealthMark({ d }: { d: DatasetSummary }) {
  const h = d.health;
  if (!h) return null;
  const words =
    h.fail === 0 && h.warn === 0
      ? 'checks pass'
      : [h.fail > 0 ? `${h.fail} failed` : null, h.warn > 0 ? `${h.warn} ${h.warn === 1 ? 'warning' : 'warnings'}` : null]
          .filter(Boolean)
          .join(', ');
  const level = h.fail > 0 ? 'fail' : h.warn > 0 ? 'warn' : 'pass';
  return (
    <Link
      to="/d/$"
      params={{ _splat: d.name }}
      search={{ view: 'health' }}
      className={`ds-card-health ds-card-health--${level} data`}
      aria-label={`Health: ${words}`}
    >
      <Icon name={level} /> {words}
    </Link>
  );
}

// Real previews where the worker has built them; otherwise the dataset's
// most common file types as tiles — never a blank square, and never a
// clear thumbnail of a restricted dataset (the server sends none).
// `thumbs` is undefined while the links for this card are on their way:
// its pictures' room is kept, so nothing moves when they come.
function Mosaic({ dataset: d, thumbs }: { dataset: DatasetSummary; thumbs: DatasetSummary['mosaic'] | undefined }) {
  if (d.pictures > 0 && thumbs === undefined) {
    return <span className={`mosaic mosaic--${Math.min(d.pictures, 4)} skeleton-block`} aria-hidden="true" />;
  }
  if (thumbs && thumbs.length > 0) {
    return (
      <span className={`mosaic mosaic--${Math.min(thumbs.length, 4)}`} aria-hidden="true">
        {thumbs.slice(0, 4).map((m) => (
          <Thumb key={m.hash} src={m.url} alt="" label="" lazy />
        ))}
      </span>
    );
  }
  const tiles = d.types.slice(0, 4);
  return (
    <span className={`mosaic mosaic--types mosaic--${Math.max(1, tiles.length)}`} aria-hidden="true">
      {tiles.length === 0 ? (
        <span className="mosaic-type mosaic-type--empty data">no items yet</span>
      ) : (
        // Data that is not pictures: each kind of file with how many, so a
        // card says what the dataset holds instead of showing a pale tile.
        tiles.map((t) => (
          <span key={t.ext} className="mosaic-type data">
            <TypeIcon ext={t.ext} className="mosaic-type-icon" />
            <span className="mosaic-type-ext">{t.ext}</span>
            <span className="mosaic-type-count">{t.count.toLocaleString()}</span>
          </span>
        ))
      )}
    </span>
  );
}
