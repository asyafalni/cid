import type { DatasetSummary } from './api';
import { modalities, modalityLabel, modalityOf } from './modality';
import { matcher } from './search';

// The home page's filters (docs/dashboard.md §4.1): what the sidebar
// offers, how a dataset answers each, and the counts beside every value.
// The listing is already in the browser, so all of it is arithmetic here:
// a click filters with no request.

export type HomeSearch = {
  q?: string;
  group?: string;
  kind?: 'files' | 'annotated' | 'model';
  type?: string;
  modality?: string;
  size?: SizeBucket;
  released?: 'yes' | 'no';
  restricted?: 'yes' | 'no';
  health?: 'fail' | 'warn' | 'pass';
  license?: string;
  task?: string;
  sort?: 'name' | 'size' | 'items' | 'reads';
  layout?: 'list';
};

/** How many items a dataset holds, in steps a person can tell apart. */
export const sizeBuckets = ['tiny', 'small', 'medium', 'large', 'huge'] as const;
export type SizeBucket = (typeof sizeBuckets)[number];
const sizeLabel: Record<SizeBucket, string> = {
  tiny: '< 1K items',
  small: '1K–100K',
  medium: '100K–1M',
  large: '1M–10M',
  huge: '> 10M',
};
function sizeOf(items: number): SizeBucket {
  return items < 1_000 ? 'tiny' : items < 100_000 ? 'small' : items < 1_000_000 ? 'medium' : items < 10_000_000 ? 'large' : 'huge';
}

/** The filters a facet group sets, in the order the sidebar draws them. */
export const facetKeys = ['group', 'kind', 'modality', 'task', 'type', 'size', 'license', 'released', 'restricted', 'health'] as const;
export type FacetKey = (typeof facetKeys)[number];

export const facetTitle: Record<FacetKey, string> = {
  group: 'Groups',
  kind: 'Kind',
  modality: 'Modality',
  task: 'Task',
  type: 'File type',
  size: 'Size',
  license: 'License',
  released: 'Releases',
  restricted: 'Access',
  health: 'Health',
};

/** A value as its group shows it. */
export function valueLabel(key: FacetKey, value: string): string {
  switch (key) {
    case 'type':
      return value === 'file' ? 'no extension' : value;
    case 'modality':
      return modalityLabel[value as keyof typeof modalityLabel] ?? value;
    case 'size':
      return sizeLabel[value as SizeBucket] ?? value;
    case 'released':
      return value === 'yes' ? 'has releases' : 'none yet';
    case 'restricted':
      return value === 'yes' ? 'restricted' : 'open';
    case 'health':
      return value === 'fail' ? 'failing' : value === 'warn' ? 'warnings' : 'passing';
    default:
      return value;
  }
}

/** The head's checks as one word, or nothing while they are not kept yet. */
function healthOf(d: DatasetSummary): 'fail' | 'warn' | 'pass' | null {
  if (!d.health) return null;
  return d.health.fail > 0 ? 'fail' : d.health.warn > 0 ? 'warn' : 'pass';
}

/** Every group a dataset is in: each folder of its path, outermost first. */
function groupsOf(name: string): string[] {
  const parts = name.split('/').slice(0, -1);
  return parts.map((_, i) => parts.slice(0, i + 1).join('/'));
}

function passes(d: DatasetSummary, key: FacetKey, s: HomeSearch): boolean {
  switch (key) {
    case 'group':
      return !s.group || d.name.startsWith(`${s.group}/`);
    case 'kind':
      return !s.kind || d.kind === s.kind;
    case 'type':
      return !s.type || d.types.some((t) => t.ext === s.type);
    case 'modality':
      return !s.modality || d.types.some((t) => modalityOf(t.ext) === s.modality);
    case 'size':
      return !s.size || sizeOf(d.items) === s.size;
    case 'released':
      return !s.released || (s.released === 'yes') === Boolean(d.latest_release);
    case 'restricted':
      return !s.restricted || (s.restricted === 'yes') === d.restricted;
    case 'health':
      return !s.health || healthOf(d) === s.health;
    case 'license':
      return !s.license || (d.licenses ?? []).includes(s.license);
    case 'task':
      return !s.task || (d.tasks ?? []).includes(s.task);
  }
}

/** The datasets the search and every filter let through, but `except`'s own. */
export function matching(datasets: DatasetSummary[], s: HomeSearch, except?: FacetKey): DatasetSummary[] {
  // The search through the one engine (search.ts), asked of the whole
  // listing: a typo is forgiven only when nothing holds the word as typed.
  const found = s.q ? matcher(datasets, s.q) : null;
  return datasets.filter((d) => (found === null || found(d) !== null) && facetKeys.every((k) => k === except || passes(d, k, s)));
}

export type FacetValue = { value: string; count: number; depth: number };

/** A group's values, each counted against the other filters (so a value
 * never promises more than a click on it gives), over every value the
 * server's datasets have: one that would give nothing stays, dimmed. */
export function facetValues(key: FacetKey, datasets: DatasetSummary[], s: HomeSearch): FacetValue[] {
  const valuesOf = (d: DatasetSummary): string[] => {
    switch (key) {
      case 'group':
        return groupsOf(d.name);
      case 'kind':
        return [d.kind];
      case 'type':
        return d.types.map((t) => t.ext);
      case 'modality':
        return [...new Set(d.types.map((t) => modalityOf(t.ext)))];
      case 'size':
        return [sizeOf(d.items)];
      case 'released':
        return [d.latest_release ? 'yes' : 'no'];
      case 'restricted':
        return [d.restricted ? 'yes' : 'no'];
      case 'health': {
        const h = healthOf(d);
        return h ? [h] : [];
      }
      case 'license':
        return d.licenses ?? [];
      case 'task':
        return d.tasks ?? [];
    }
  };
  const counts = new Map<string, number>();
  // How common each value is over everything: the order, which a filter
  // must not shuffle under the pointer.
  const overall = new Map<string, number>();
  for (const d of datasets)
    for (const v of valuesOf(d)) {
      if (!counts.has(v)) counts.set(v, 0);
      overall.set(v, (overall.get(v) ?? 0) + 1);
    }
  for (const d of matching(datasets, s, key)) for (const v of valuesOf(d)) counts.set(v, (counts.get(v) ?? 0) + 1);
  const all = [...counts].map(([value, count]) => ({ value, count, depth: key === 'group' ? value.split('/').length - 1 : 0 }));
  const fixed: Partial<Record<FacetKey, string[]>> = {
    kind: ['annotated', 'files', 'model'],
    modality: modalities,
    size: [...sizeBuckets],
    released: ['yes', 'no'],
    restricted: ['yes', 'no'],
    health: ['fail', 'warn', 'pass'],
  };
  const order = fixed[key];
  if (order) return all.sort((a, b) => order.indexOf(a.value) - order.indexOf(b.value));
  // Groups read as a tree, in path order; file types most common first.
  if (key === 'group') return all.sort((a, b) => a.value.localeCompare(b.value));
  return all.sort((a, b) => overall.get(b.value)! - overall.get(a.value)! || a.value.localeCompare(b.value));
}

/** A group is drawn when it has a choice to offer: two values, or one in
 * use. The path tree, when some folder does not hold every dataset. */
export function worthShowing(key: FacetKey, values: FacetValue[], s: HomeSearch, datasets: DatasetSummary[]): boolean {
  if (s[key] !== undefined) return true;
  if (key === 'group') return values.some((v) => datasets.some((d) => !d.name.startsWith(`${v.value}/`)));
  return values.length > 1;
}
