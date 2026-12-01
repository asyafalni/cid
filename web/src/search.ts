import type { DatasetSummary } from './api';
import { modalities, modalityLabel, modalityOf, type Modality } from './modality';

/** A modality by the word a person types: its label (`audio`) or its name. */
function modalityByWord(word: string): Modality | undefined {
  return modalities.find((m) => m === word || modalityLabel[m] === word || (m === 'weights' && word === 'weights'));
}
import { recentDatasets } from './recent';

// Search, the front door (docs/dashboard.md §4.1, roadmap U17): one engine
// behind the top-bar box, the home page and the palette, so a thing found
// in one is found in all, in the same order. It works on the listing the
// browser already holds: no request per keystroke.
//
// It stays light on purpose (the owner's rule, 2026-11-28): smart and
// predictive over the small listing already here, never an index of
// everything. Getting better means ranking and guessing better, not
// storing more.
//
// Words in any order, every one of them found somewhere. A name's start
// beats its middle, the last part of a path beats a folder above it, a
// name beats a class beats an owner; one mistyped letter still finds a
// name. Each hit says why: the stretch of the name that matched, or the
// class, owner or file type that did.

/** A stretch of a text, `[from, to)`. */
export type Mark = [number, number];

export type Hit = {
  dataset: DatasetSummary;
  score: number;
  /** The stretches of the name the words matched, in order, not overlapping. */
  marks: Mark[];
  /** What else matched, when a word was not in the name: "class person". */
  why: string[];
};

/** What a search's filter words ask for (`kind:model class:person`). */
export type Asked = {
  kind?: 'files' | 'annotated' | 'model';
  type?: string;
  modality?: Modality;
  group?: string;
  health?: 'fail' | 'warn' | 'pass';
  restricted?: boolean;
  released?: boolean;
  license?: string;
  task?: string;
  classes: string[];
  owners: string[];
};

/** The filter words, and what each one's values are, for the box to offer. */
export const filterWords = {
  kind: 'files, annotated or model',
  type: 'a file type, as .wav',
  modality: 'image, video, audio, tabular, text, document',
  class: 'a class the annotations name',
  owner: 'an owner, by name',
  group: 'a folder of the dataset paths',
  health: 'fail, warn or pass',
  license: 'a licence the card names, as cc-by',
  task: 'a task the card names',
  is: 'restricted or open',
  has: 'release',
  no: 'release',
} as const;

export type Parsed = { words: string[]; asked: Asked };

/** A search taken apart: its plain words, lower case, and its filter
 * words. A `key:value` whose key it does not know stays a plain word; a
 * filter word half typed (`kind:`, `kind:mo`) asks for nothing yet. */
export function parse(q: string | undefined): Parsed {
  const words: string[] = [];
  const asked: Asked = { classes: [], owners: [] };
  for (const token of (q ?? '').toLowerCase().split(/\s+/).filter(Boolean)) {
    const colon = token.indexOf(':');
    const key = colon > 0 ? token.slice(0, colon) : '';
    const value = colon > 0 ? token.slice(colon + 1) : '';
    if (value === '') {
      // A filter word still being typed (`kind:`) asks for nothing yet.
      if (!(colon > 0 && key in filterWords)) words.push(token);
    } else if (key === 'kind' && (value === 'files' || value === 'annotated' || value === 'model')) {
      asked.kind = value;
    } else if (key === 'type') {
      asked.type = value.startsWith('.') || value === 'file' ? value : `.${value}`;
    } else if (key === 'modality' && modalityByWord(value)) {
      asked.modality = modalityByWord(value);
    } else if (key === 'class') {
      asked.classes.push(value);
    } else if (key === 'owner') {
      asked.owners.push(value);
    } else if (key === 'license') {
      asked.license = flat(value);
    } else if (key === 'task') {
      asked.task = flat(value);
    } else if (key === 'group') {
      asked.group = value.replace(/\/+$/, '');
    } else if (key === 'health' && (value === 'fail' || value === 'warn' || value === 'pass')) {
      asked.health = value;
    } else if (key === 'is' && (value === 'restricted' || value === 'open')) {
      asked.restricted = value === 'restricted';
    } else if ((key === 'has' || key === 'no') && (value === 'release' || value === 'releases')) {
      asked.released = key === 'has';
    } else if (key === 'kind' || key === 'modality' || key === 'health' || key === 'is' || key === 'has' || key === 'no') {
      // One of a few fixed values, not yet one of them: still being typed.
    } else {
      words.push(token);
    }
  }
  return { words, asked };
}

/** The plain words of a search, lower case, nothing empty. */
export function wordsOf(q: string | undefined): string[] {
  return parse(q).words;
}

/** Whether a dataset is what the filter words ask for. */
export function allows(d: DatasetSummary, a: Asked): boolean {
  if (a.kind && d.kind !== a.kind) return false;
  if (a.type && !d.types.some((t) => t.ext.toLowerCase() === a.type)) return false;
  if (a.modality && !d.types.some((t) => modalityOf(t.ext) === a.modality)) return false;
  if (a.group && !d.name.toLowerCase().startsWith(`${a.group}/`)) return false;
  if (a.health) {
    const h = d.health;
    if (!h) return false;
    if ((h.fail > 0 ? 'fail' : h.warn > 0 ? 'warn' : 'pass') !== a.health) return false;
  }
  if (a.restricted !== undefined && d.restricted !== a.restricted) return false;
  if (a.released !== undefined && Boolean(d.latest_release) !== a.released) return false;
  for (const c of a.classes) if (!d.classes.some((x) => x.toLowerCase().includes(c))) return false;
  for (const o of a.owners) if (!d.owners.some((x) => x.toLowerCase().includes(o))) return false;
  if (a.license && !(d.licenses ?? []).some((l) => flat(l).includes(a.license!))) return false;
  if (a.task && !(d.tasks ?? []).some((t) => flat(t).includes(a.task!))) return false;
  return true;
}

/** A licence or task as one word a filter can carry: "CC BY 4.0" is
 * `cc-by-4.0`, "object detection" `object-detection`. */
export function flat(v: string): string {
  return v
    .toLowerCase()
    .replace(/[^a-z0-9.]+/g, '-')
    .replace(/^-+|-+$/g, '');
}

/** A whole search, filter words and all, made ready to ask of each
 * dataset in turn. A mistyped word is forgiven only when no dataset
 * holds it as typed: a near miss must never crowd out, or add to, what
 * was actually asked for (typing one more letter never finds more). */
export function matcher(datasets: DatasetSummary[], q: string | undefined): (d: DatasetSummary) => Hit | null {
  const { words, asked } = parse(q);
  const none: ReadonlySet<string> = new Set();
  const loose = new Set(words.filter((w) => w.length >= 4 && !datasets.some((d) => find(d, w, false) !== null)));
  return (d) => {
    if (!allows(d, asked)) return null;
    const h = hit(d, words, loose.size > 0 ? loose : none);
    if (h === null) return null;
    // A class or an owner asked for by name is a reason too.
    for (const c of asked.classes) for (const x of d.classes) if (x.toLowerCase().includes(c) && !h.why.includes(`class ${x}`)) h.why.push(`class ${x}`);
    for (const o of asked.owners) for (const x of d.owners) if (x.toLowerCase().includes(o) && !h.why.includes(`owner ${x}`)) h.why.push(`owner ${x}`);
    return h;
  };
}

const breaks = /[/\-_. ]/;

/** One edit apart or the same: a letter wrong, missing, extra, or two swapped. */
function near(a: string, b: string): boolean {
  if (a === b) return true;
  if (Math.abs(a.length - b.length) > 1) return false;
  let i = 0;
  while (i < a.length && i < b.length && a[i] === b[i]) i++;
  if (a.length === b.length) {
    // One letter wrong, or this one and the next swapped.
    if (a.slice(i + 1) === b.slice(i + 1)) return true;
    return a[i] === b[i + 1] && a[i + 1] === b[i] && a.slice(i + 2) === b.slice(i + 2);
  }
  const [long, short] = a.length > b.length ? [a, b] : [b, a];
  return long.slice(i + 1) === short.slice(i);
}

type Found = { score: number; mark?: Mark; why?: string };

/** The best place one word is found in a dataset, or null. `loose` lets a
 * near miss of a name count: only for a word no dataset holds exactly. */
function find(d: DatasetSummary, word: string, loose: boolean): Found | null {
  const name = d.name.toLowerCase();
  const leafAt = name.lastIndexOf('/') + 1;
  let best: Found | null = null;
  const offer = (f: Found) => {
    if (best === null || f.score > best.score) best = f;
  };

  // The name: every place the word sits, the best of them kept.
  for (let at = name.indexOf(word); at !== -1; at = name.indexOf(word, at + 1)) {
    const inLeaf = at >= leafAt;
    const starts = at === 0 || breaks.test(name[at - 1]);
    const whole = starts && (at + word.length === name.length || breaks.test(name[at + word.length]));
    const score = inLeaf
      ? at === leafAt
        ? whole && at + word.length === name.length
          ? 100 // the dataset's own name, whole
          : 90 // it starts with the word
        : starts
          ? 80 // a part of it starts with the word
          : 70
      : starts
        ? 60 // a folder above it starts with the word
        : 50;
    offer({ score, mark: [at, at + word.length] });
  }
  for (const c of d.classes) {
    const v = c.toLowerCase();
    const at = v.indexOf(word);
    if (at !== -1) offer({ score: v === word ? 45 : at === 0 ? 40 : 35, why: `class ${c}` });
  }
  for (const o of d.owners) {
    const v = o.toLowerCase();
    const at = v.indexOf(word);
    if (at !== -1) offer({ score: at === 0 || v[at - 1] === ' ' ? 30 : 25, why: `owner ${o}` });
  }
  for (const t of d.types) {
    const v = t.ext.toLowerCase();
    if (v === word || v === `.${word}`) offer({ score: 30, why: `${t.count.toLocaleString()} ${t.ext} ${t.count === 1 ? 'file' : 'files'}` });
    else if (v.includes(word)) offer({ score: 20, why: `${t.ext} files` });
  }
  if (d.kind === word || (word === 'dataset' && d.kind !== 'model')) offer({ score: 15, why: d.kind });
  if (d.latest_release && d.latest_release.toLowerCase().includes(word)) offer({ score: 15, why: `release ${d.latest_release}` });
  // What it is for, in its owners' words: next to the name, the thing a
  // person is likeliest to remember a dataset by.
  if (d.about) {
    const text = d.about.toLowerCase();
    const at = text.indexOf(word);
    if (at !== -1) offer({ score: at === 0 || breaks.test(text[at - 1]) ? 48 : 42, why: `about: “${around(d.about, at, word.length)}”` });
  }
  // What people wrote: the newest release's notes, then the newest commit
  // messages. A word there is a weaker reason than one in the name, and
  // the reason quotes a little of it.
  if (d.notes) {
    const at = d.notes.toLowerCase().indexOf(word);
    if (at !== -1) offer({ score: 18, why: `${d.latest_release ?? 'release'} notes: “${around(d.notes, at, word.length)}”` });
  }
  for (const m of d.messages ?? []) {
    const at = m.toLowerCase().indexOf(word);
    if (at !== -1) {
      offer({ score: 12, why: `commit “${around(m, at, word.length)}”` });
      break;
    }
  }

  // One mistyped letter, in a name only, and only for a word long enough
  // that a near miss means something.
  if (best === null && loose && word.length >= 4) {
    let at = 0;
    for (const part of name.split(breaks)) {
      const head = part.slice(0, word.length);
      if (near(part, word) || (part.length > word.length && near(head, word))) {
        const len = near(part, word) ? part.length : word.length;
        offer({ score: at >= leafAt ? 40 : 30, mark: [at, at + len] });
      }
      at += part.length + 1;
    }
  }
  return best;
}

/** A few words either side of a match, for a reason to quote. */
function around(text: string, at: number, length: number): string {
  const reach = 24;
  let from = Math.max(0, at - reach);
  let to = Math.min(text.length, at + length + reach);
  // To whole words, where the cut falls inside one.
  if (from > 0) from = text.indexOf(' ', from) + 1 || from;
  if (to < text.length) {
    const space = text.lastIndexOf(' ', to);
    if (space > at + length) to = space;
  }
  // On one line: notes may run over several.
  const said = text.slice(from, to).replace(/\s+/g, ' ').trim();
  return `${from > 0 ? '…' : ''}${said}${to < text.length ? '…' : ''}`;
}

/** Overlapping or touching stretches made one, in order. */
function merged(marks: Mark[]): Mark[] {
  const out: Mark[] = [];
  for (const m of [...marks].sort((a, b) => a[0] - b[0])) {
    const last = out[out.length - 1];
    if (last && m[0] <= last[1]) last[1] = Math.max(last[1], m[1]);
    else out.push([m[0], m[1]]);
  }
  return out;
}

/** A dataset against the words: null unless every word is found in it.
 * The words in `loose` may be one letter off a name. */
function hit(d: DatasetSummary, words: string[], loose: ReadonlySet<string>): Hit | null {
  let score = 0;
  const marks: Mark[] = [];
  const why: string[] = [];
  for (const w of words) {
    const f = find(d, w, loose.has(w));
    if (f === null) return null;
    score += f.score;
    if (f.mark) marks.push(f.mark);
    if (f.why && !why.includes(f.why)) why.push(f.why);
  }
  return { dataset: d, score, marks: merged(marks), why };
}

/** How much being this person's own counts: less than the step between
 * two kinds of match (ten), so it orders equals and near equals and never
 * lifts a worse match over a better one. */
const own_most = 6;

/** The datasets the words find, best first. No words: all of them, as given.
 * Among matches as good as each other, the ones this person starred or
 * opened lately come first (the likeliest to be meant, and it costs
 * nothing: the star is in the listing, the visits in this browser), then
 * the one read more, then by name, so the order is the same everywhere
 * and never the server's. */
export function search(datasets: DatasetSummary[], q: string | undefined): Hit[] {
  if ((q ?? '').trim() === '') return datasets.map((d) => ({ dataset: d, score: 0, marks: [], why: [] }));
  const ask = matcher(datasets, q);
  const recent = recentDatasets();
  const hits: Hit[] = [];
  for (const d of datasets) {
    const h = ask(d);
    if (!h) continue;
    const visited = recent.indexOf(d.name);
    h.score += Math.max(d.starred ? own_most : 0, visited === -1 ? 0 : Math.max(own_most - 1 - visited, 1));
    hits.push(h);
  }
  // Filter words alone rank nothing: the order given is kept.
  if (wordsOf(q).length === 0) return hits;
  return hits.sort((a, b) => b.score - a.score || b.dataset.reads_30d - a.dataset.reads_30d || a.dataset.name.localeCompare(b.dataset.name));
}

/** A text cut at its marks: the pieces, each said to be marked or not. */
export function pieces(text: string, marks: Mark[]): { text: string; marked: boolean }[] {
  const out: { text: string; marked: boolean }[] = [];
  let at = 0;
  for (const [from, to] of marks) {
    if (from > at) out.push({ text: text.slice(at, from), marked: false });
    out.push({ text: text.slice(from, to), marked: true });
    at = to;
  }
  if (at < text.length) out.push({ text: text.slice(at), marked: false });
  return out;
}

export type Offer = { text: string; says: string; count?: number };

/** What the box offers while a filter word is being typed: the words
 * themselves for a start of one (`ki`), and for `kind:` its values, each
 * with how many datasets it would leave under the rest of the search. */
export function offers(datasets: DatasetSummary[], q: string): Offer[] {
  const tokens = q.split(/\s+/);
  const last = (tokens[tokens.length - 1] ?? '').toLowerCase();
  if (last === '') return [];
  const rest = tokens.slice(0, -1).join(' ');
  const colon = last.indexOf(':');
  if (colon === -1) {
    if (last.length < 2) return [];
    return Object.entries(filterWords)
      .filter(([key]) => key.startsWith(last) && key !== last)
      .map(([key, says]) => ({ text: `${key}:`, says }));
  }
  const key = last.slice(0, colon);
  const typed = last.slice(colon + 1);
  if (!(key in filterWords)) return [];
  const ask = matcher(datasets, rest);
  const within = datasets.filter((d) => ask(d) !== null);
  const counts = new Map<string, number>();
  const add = (v: string) => counts.set(v, (counts.get(v) ?? 0) + 1);
  for (const d of within) {
    if (key === 'kind') add(d.kind);
    else if (key === 'type') for (const t of d.types) add(t.ext.toLowerCase());
    else if (key === 'modality') for (const m of new Set(d.types.map((t) => modalityOf(t.ext)))) add(modalityLabel[m]);
    else if (key === 'class') for (const c of d.classes) add(c.toLowerCase());
    else if (key === 'owner') for (const o of d.owners) add(o.toLowerCase().split(' ')[0]);
    else if (key === 'license') for (const l of d.licenses ?? []) add(flat(l));
    else if (key === 'task') for (const t of d.tasks ?? []) add(flat(t));
    else if (key === 'group') {
      const parts = d.name.toLowerCase().split('/').slice(0, -1);
      parts.forEach((_, i) => add(parts.slice(0, i + 1).join('/')));
    } else if (key === 'health') {
      if (d.health) add(d.health.fail > 0 ? 'fail' : d.health.warn > 0 ? 'warn' : 'pass');
    } else if (key === 'is') add(d.restricted ? 'restricted' : 'open');
    else if (key === 'has' && d.latest_release) add('release');
    else if (key === 'no' && !d.latest_release) add('release');
  }
  return [...counts]
    .filter(([v]) => v.includes(typed) && v !== typed)
    .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
    .slice(0, 6)
    .map(([v, count]) => ({ text: `${key}:${v}`, says: '', count }));
}

/** A search with the filter words the home page has its own controls for
 * taken out of it: what is left to search by (plain words, `class:` and
 * `owner:`), and the filters to set instead, so they show as the
 * sidebar's chips and can be taken off there. */
export function lift(q: string | undefined): {
  q: string | undefined;
  filters: { kind?: Asked['kind']; type?: string; modality?: string; group?: string; health?: Asked['health']; restricted?: 'yes' | 'no'; released?: 'yes' | 'no' };
} {
  const kept: string[] = [];
  const filters: ReturnType<typeof lift>['filters'] = {};
  for (const token of (q ?? '').split(/\s+/).filter(Boolean)) {
    const { words, asked } = parse(token);
    if (words.length > 0 || asked.classes.length > 0 || asked.owners.length > 0 || asked.license || asked.task) kept.push(token);
    else if (asked.kind) filters.kind = asked.kind;
    else if (asked.type) filters.type = asked.type;
    else if (asked.modality) filters.modality = asked.modality;
    else if (asked.group) filters.group = asked.group;
    else if (asked.health) filters.health = asked.health;
    else if (asked.restricted !== undefined) filters.restricted = asked.restricted ? 'yes' : 'no';
    else if (asked.released !== undefined) filters.released = asked.released ? 'yes' : 'no';
  }
  return { q: kept.length > 0 ? kept.join(' ') : undefined, filters };
}
