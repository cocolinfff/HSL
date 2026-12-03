// Material Design 3 (M3) dark tonal surface & blue/slate color tokens for HSL.

// M3 Surface Hierarchy (tonal elevation, no harsh black)
export const BG_ROOT: string = '#111318';        // surface
export const BG_TOP_GLOW: string = '#151820';    // subtle header tint
export const BG_RAIL: string = '#171A21';        // surfaceContainerLow
export const BG_DOCK: string = '#191C22';        // surfaceContainerLow (bars)
export const BG_CARD: string = '#1D2026';        // surfaceContainer
export const BG_CARD_ALT: string = '#272A31';    // surfaceContainerHigh
export const BG_INPUT: string = '#15181E';       // recessed surface
export const BG_TRACK: string = '#32353D';       // surfaceContainerHighest
export const BG_OVERLAY: string = '#B80B0D12';   // scrim

// M3 Outlines
export const BORDER: string = '#2E323B';         // outlineVariant (subtle)
export const BORDER_SOFT: string = '#3D424D';    // outlineVariant strong
export const BORDER_HI: string = '#7EA8F8';      // primary outline focus

// M3 On-Surface Text
export const FG: string = '#E3E2E6';             // onSurface
export const FG_SUB: string = '#C4C6D0';         // onSurfaceVariant
export const DIM: string = '#8E9099';            // outline / muted label

// M3 Primary (Sky / Periwinkle Blue)
export const ACCENT: string = '#A8C7FA';         // primary
export const ACCENT_DARK: string = '#8AB4F8';    // primary pressed/gradient
export const ACCENT_SOFT: string = '#1F3760';    // primaryContainer
export const ACCENT_BORDER: string = '#38588F';  // primaryContainer border
export const ACCENT_TEXT: string = '#062E6F';    // onPrimary
export const ON_ACCENT_SOFT: string = '#D3E3FD'; // onPrimaryContainer

// M3 Secondary & Tertiary Tonal Containers
export const BTN_SEC: string = '#272B35';        // secondaryContainer
export const BTN_SEC_HI: string = '#323846';
export const TERTIARY: string = '#7FCFB8';       // tertiary (mint teal)
export const TERTIARY_SOFT: string = '#183830';  // tertiaryContainer
export const ON_TERTIARY_SOFT: string = '#B6F2DF';

// M3 Semantic Status
export const OK: string = '#81C995';
export const OK_SOFT: string = '#173322';
export const WARN: string = '#F6C86E';
export const WARN_SOFT: string = '#332914';
export const ERR: string = '#F2B8B5';
export const ERR_SOFT: string = '#4A1B1A';
export const INFO: string = '#A8C7FA';
export const INFO_SOFT: string = '#1F3760';

export interface ProgressInfo {
  phase: string;
  detail: string;
  percent: number; // 0..100, or -1 for indeterminate
  stepIndex?: number;
  stepTotal?: number;
}

export type ProgressCallback = (info: ProgressInfo) => void;

export function formatSpeed(bytesPerSec: number): string {
  if (bytesPerSec <= 0) {
    return '';
  }
  if (bytesPerSec >= 1e6) {
    return (bytesPerSec / 1e6).toFixed(1) + ' MB/s';
  }
  if (bytesPerSec >= 1e3) {
    return (bytesPerSec / 1e3).toFixed(0) + ' KB/s';
  }
  return bytesPerSec.toFixed(0) + ' B/s';
}

export function formatBytes(bytes: number): string {
  if (bytes <= 0) {
    return '0 B';
  }
  if (bytes >= 1e9) {
    return (bytes / 1e9).toFixed(2) + ' GB';
  }
  if (bytes >= 1e6) {
    return (bytes / 1e6).toFixed(1) + ' MB';
  }
  if (bytes >= 1e3) {
    return (bytes / 1e3).toFixed(0) + ' KB';
  }
  return bytes.toString() + ' B';
}

export function formatRelativeTime(ts: number): string {
  if (ts <= 0) {
    return '从未运行';
  }
  const diffMs: number = Date.now() - ts;
  if (diffMs < 0) {
    return '刚刚';
  }
  const sec: number = Math.floor(diffMs / 1000);
  if (sec < 60) {
    return '刚刚';
  }
  const min: number = Math.floor(sec / 60);
  if (min < 60) {
    return min.toString() + ' 分钟前';
  }
  const hr: number = Math.floor(min / 60);
  if (hr < 24) {
    return hr.toString() + ' 小时前';
  }
  const day: number = Math.floor(hr / 24);
  if (day < 30) {
    return day.toString() + ' 天前';
  }
  return formatDateTime(ts);
}

export function formatDateTime(ts: number): string {
  if (ts <= 0) {
    return '-';
  }
  const d: Date = new Date(ts);
  const m: string = (d.getMonth() + 1).toString().padStart(2, '0');
  const day: string = d.getDate().toString().padStart(2, '0');
  const h: string = d.getHours().toString().padStart(2, '0');
  const min: string = d.getMinutes().toString().padStart(2, '0');
  return m + '-' + day + ' ' + h + ':' + min;
}
