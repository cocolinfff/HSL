// Shared visual tokens and formatting helpers for the HSL HarmonyOS PC launcher.

export const BG_ROOT: string = '#090B10';
export const BG_TOP_GLOW: string = '#131826';
export const BG_RAIL: string = '#0E121B';
export const BG_DOCK: string = '#0F131D';
export const BG_CARD: string = '#131824';
export const BG_CARD_ALT: string = '#1A2133';
export const BG_INPUT: string = '#0B0E16';
export const BG_OVERLAY: string = '#CC07090E';

export const BORDER: string = '#1F2636';
export const BORDER_SOFT: string = '#2B3449';
export const BORDER_HI: string = '#B88D2E';

export const FG: string = '#F2F4F8';
export const FG_SUB: string = '#A8B1C6';
export const DIM: string = '#6D768D';

export const ACCENT: string = '#E2B646';
export const ACCENT_DARK: string = '#C49224';
export const ACCENT_SOFT: string = '#282112';
export const ACCENT_BORDER: string = '#54421B';
export const ACCENT_TEXT: string = '#140F04';

export const BTN_SEC: string = '#1C2232';
export const BTN_SEC_HI: string = '#252D42';

export const OK: string = '#4ADE80';
export const OK_SOFT: string = '#10291B';
export const WARN: string = '#FBBF24';
export const WARN_SOFT: string = '#2A200D';
export const ERR: string = '#F87171';
export const ERR_SOFT: string = '#30161B';
export const INFO: string = '#60A5FA';
export const INFO_SOFT: string = '#132238';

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
