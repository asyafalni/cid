import { extOf } from './browseFilter';
import { Icon, type IconName } from './icons';
import { modalityIcon, modalityOf } from './modality';

/** The icon for a file of this type: its modality's. */
function typeIcon(ext: string): IconName {
  return modalityIcon[modalityOf(ext)];
}

/** A file with no preview, as itself: what kind of file it is, drawn, and
 * its type in words. Never a blank square (docs/dashboard.md, principles). */
export function TypeTile({ path }: { path: string }) {
  const ext = extOf(path);
  return (
    <span className="tile-type data">
      <Icon name={typeIcon(ext)} />
      {ext}
    </span>
  );
}

/** The same drawing alone, for a card's mosaic of types. */
export function TypeIcon({ ext, className }: { ext: string; className?: string }) {
  return <Icon name={typeIcon(ext)} size="1.75rem" className={className} />;
}
