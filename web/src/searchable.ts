import { useQuery } from '@tanstack/react-query';
import { getSearchWords, listDatasets, type DatasetSummary } from './api';

// The listing as search reads it (roadmap U17, "search stays light"): the
// bare listing every page shares, with the words search reads (a card's
// purpose, release notes, commit messages) laid over it once they are
// asked for. They are asked for when a search box is first used, so a
// page that is only looked at never loads them; until they come, search
// finds by name, class, type and owner.
export function useSearchable(wanted: boolean): { datasets: DatasetSummary[]; pending: boolean; words: boolean } {
  const listing = useQuery({ queryKey: ['datasets'], queryFn: listDatasets, enabled: wanted });
  const words = useQuery({ queryKey: ['search-words'], queryFn: getSearchWords, enabled: wanted, staleTime: 5 * 60_000 });
  const base = listing.data?.datasets ?? [];
  if (!words.data) return { datasets: base, pending: listing.isPending, words: false };
  const said = new Map(words.data.datasets.map((w) => [w.name, w]));
  return {
    datasets: base.map((d) => {
      const w = said.get(d.name);
      return w ? { ...d, about: w.about, notes: w.notes, messages: w.messages } : d;
    }),
    pending: listing.isPending,
    words: true,
  };
}
