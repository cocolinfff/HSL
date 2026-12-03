// Shared visual tokens and formatting helpers for the HSL HarmonyOS PC launcher.

export const BG_ROOT: string = '#0B0D12';
export const BG_RAIL: string = '#10131B';
export const BG_DOCK: string = '#121620';
export const BG_CARD: string = '#161A24';
export const BG_CARD_ALT: string = '#1D2230';
export const BG_INPUT: string = '#0E1118';

export const BORDER: string = '#252B3B';
export const BORDER_HI: string = '#9B7B27';

export const FG: string = '#EEF0F6';
export const FG_SUB: string = '#B4BACB';
export const DIM: string = '#7C8499';

export const ACCENT: string = '#D4A838';
export const ACCENT_SOFT: string = '#2A2212';
export const ACCENT_TEXT: string = '#120E05';

export const BTN_SEC: string = '#232938';
export const BTN_SEC_HI: string = '#2D3448';

export const OK: string = '#4ADE80';
export const OK_SOFT: string = '#12291C';
export const WARN: string = '#FBBF24';
export const WARN_SOFT: string = '#2B210E';
export const ERR: string = '#F87171';
export const ERR_SOFT: string = '#33171B';
export const INFO: string = '#60A5FA';
export const INFO_SOFT: string = '#152236';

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
