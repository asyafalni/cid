import { useEffect } from 'react';
import { useQuery } from '@tanstack/react-query';
import { useNavigate, useParams, useSearch } from '@tanstack/react-router';
import { ApiError, getOverview } from '../api';
import { BrowseTab } from './BrowseTab';
import { AirshipMark } from '../Airship';

/** What an embed page keeps in its URL: the version it is pinned to, and
 *  Browse's own filters and open item, so a framed view is a link too. */
export type EmbedSearch = {
  release?: string;
  commit?: string;
  item?: string;
  mode?: 'table' | 'gallery' | 'list' | 'sql';
  q?: string;
  split?: string;
  class?: string;
  type?: string;
  anns?: string;
  attr?: string;
  identity?: string;
  size?: string;
  author?: string;
  policy?: string;
  num?: string;
  num_from?: string;
  num_to?: string;
  rows?: string;
  row?: number;
};

// A dataset's Browse, framed in another page of the same site (a wiki):
// no top bar, no footer, nothing that changes anything (it reads only),
// always one version, and never a restricted dataset (docs/roadmap.md,
// U10). The server lets the origins CID_EMBED_ORIGINS names frame these
// pages and no others; the session cookie reaches a frame only on the
// same site, so a viewer must be signed in to this cid.
export function Embed() {
  const { _splat: name = '' } = useParams({ strict: false });
  const search = useSearch({ strict: false }) as EmbedSearch;
  const navigate = useNavigate();
  const setSearch = (patch: Partial<EmbedSearch>) =>
    void navigate({ to: '/embed/d/$', params: { _splat: name }, search: (old: Record<string, unknown>) => ({ ...old, ...patch }), replace: true });
  const query = useQuery({
    queryKey: ['overview', name, search.release ?? null, search.commit ?? null, null],
    queryFn: () => getOverview(name, search.release, search.commit),
    retry: false,
  });
  const o = query.data;
  // Always one version: with none asked for, the newest release (or the
  // head, before any), written into the URL.
  const unpinned = !search.release && !search.commit;
  const target = o && unpinned && !o.restricted ? (o.commits.find((c) => c.release)?.release ?? null) : null;
  const headCommit = o?.commits[0]?.id ?? null;
  useEffect(() => {
    if (!o || !unpinned || o.restricted) return;
    void navigate({
      to: '/embed/d/$',
      params: { _splat: name },
      search: target ? { release: target } : headCommit ? { commit: headCommit } : {},
      replace: true,
    });
  }, [o, unpinned, target, headCommit, name, navigate]);

  const full = `/d/${name}?${new URLSearchParams({ view: 'browse', ...(search.release ? { release: search.release } : search.commit ? { commit: search.commit } : {}) })}`;
  const bar = (
    <header className="embed-bar">
      <a href={full} target="_blank" rel="noopener" className="embed-name data">
        {name}
      </a>
      {search.release && <span className="embed-version data">{search.release}</span>}
      {!search.release && search.commit && <span className="embed-version data">{search.commit.slice(0, 8)}</span>}
      <a href={full} target="_blank" rel="noopener" className="embed-by quiet">
        <AirshipMark className="embed-logo" /> open in cid
      </a>
    </header>
  );

  if (query.isError) {
    const err = query.error;
    const signedOut = err instanceof ApiError && err.status === 401;
    return (
      <div className="embed">
        {bar}
        <p className="embed-note">
          {signedOut ? (
            <>
              Sign in to cid to see this dataset here:{' '}
              <a href="/signin" target="_blank" rel="noopener">
                sign in
              </a>
              , then reload this page.
            </>
          ) : err instanceof ApiError && err.status === 404 ? (
            `No dataset is named ${name}, or it is not open to you.`
          ) : (
            'cid did not answer. Reload this page in a moment.'
          )}
        </p>
      </div>
    );
  }
  if (o?.restricted)
    return (
      <div className="embed">
        {bar}
        <p className="embed-note">This dataset is restricted: it is shown only in cid itself, where each view of it is logged.</p>
      </div>
    );
  if (!o || unpinned) return <div className="embed" aria-busy="true">{bar}</div>;
  const commit = o.pinned_commit ?? o.commits[0]?.id ?? null;
  return (
    <div className="embed">
      {bar}
      <main>
        <BrowseTab
          embedded
          name={name}
          overview={o}
          commit={commit}
          openItem={search.item}
          onOpenItem={(path) => setSearch({ item: path, rows: undefined, row: undefined })}
          rowFilter={search.rows}
          onRowFilter={(rows) => setSearch({ rows })}
          row={search.row === undefined ? undefined : String(search.row)}
          onRow={(row) => setSearch({ row: row === undefined ? undefined : Number(row) })}
          filters={{ mode: search.mode, q: search.q, split: search.split, cls: search.class, type: search.type, anns: search.anns, attr: search.attr, identity: search.identity, size: search.size, author: search.author, policy: search.policy, num: search.num, numFrom: search.num_from, numTo: search.num_to }}
          onFilters={(patch) => setSearch(patch as Partial<EmbedSearch>)}
        />
      </main>
    </div>
  );
}
