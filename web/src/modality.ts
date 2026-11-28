import type { IconName } from './icons';

// What kind of thing a file is, from its type: the dashboard's word for a
// file's modality (docs/dashboard.md §4.1), drawn with its icon on type
// tiles and as a home page filter. Read from the extension only: cid never
// opens a file to decide (invariant 15).

export type Modality = 'image' | 'video' | 'sound' | 'table' | 'text' | 'document' | 'weights' | 'other';

/** In the order the sidebar offers them. */
export const modalities: Modality[] = ['image', 'video', 'sound', 'table', 'text', 'document', 'weights', 'other'];

export const modalityLabel: Record<Modality, string> = {
  image: 'image',
  video: 'video',
  sound: 'audio',
  table: 'tabular',
  text: 'text',
  document: 'document',
  weights: 'model weights',
  other: 'other',
};

export const modalityIcon: Record<Modality, IconName> = {
  image: 'image',
  video: 'video',
  sound: 'sound',
  table: 'table',
  text: 'text',
  document: 'document',
  weights: 'weights',
  other: 'file',
};

/** A file type's modality (an extension as `extOf` gives it, `.wav`). */
export function modalityOf(ext: string): Modality {
  const e = ext.toLowerCase();
  if (/^\.(png|jpe?g|webp|gif|bmp|tiff?|svg|heic|avif)$/.test(e)) return 'image';
  if (/^\.(mp4|mov|mkv|webm|avi)$/.test(e)) return 'video';
  if (/^\.(wav|mp3|flac|ogg|m4a|opus|aac)$/.test(e)) return 'sound';
  if (/^\.(csv|tsv|parquet|jsonl|xlsx?|arrow|feather)$/.test(e)) return 'table';
  if (/^\.(txt|md|json|ya?ml|xml|log|ini|toml|html?|srt|vtt)$/.test(e)) return 'text';
  if (/^\.(pdf|docx?|pptx?|epub)$/.test(e)) return 'document';
  if (/^\.(bin|safetensors|pt|pth|onnx|gguf|ckpt|h5|npy|npz|pkl)$/.test(e)) return 'weights';
  return 'other';
}
