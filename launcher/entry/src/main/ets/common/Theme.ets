// Material Design 3 dynamic theme palettes & corner radius presets for HSL.

export interface ThemePalette {
  id: string;
  label: string;
  swatch: string;
  isDark: boolean;
  bgRoot: string;
  bgDock: string;
  bgCard: string;
  bgCardAlt: string;
  bgInput: string;
  bgTrack: string;
  bgOverlay: string;
  border: string;
  borderSoft: string;
  borderHi: string;
  fg: string;
  fgSub: string;
  dim: string;
  accent: string;
  accentSoft: string;
  accentText: string;
  onAccentSoft: string;
  btnSec: string;
  tertiary: string;
  tertiarySoft: string;
  onTertiarySoft: string;
  ok: string;
  okSoft: string;
  warn: string;
  warnSoft: string;
  err: string;
  errSoft: string;
  info: string;
  infoSoft: string;
}

export interface RadiusTokens {
  id: string;
  label: string;
  card: number;
  item: number;
  btn: number;
  chip: number;
  modal: number;
  input: number;
}

export const THEME_PRESETS: ThemePalette[] = [
  {
    id: 'blue',
    label: '晴空蓝',
    swatch: '#A8C7FA',
    isDark: true,
    bgRoot: '#111318',
    bgDock: '#191C22',
    bgCard: '#1D2026',
    bgCardAlt: '#272A31',
    bgInput: '#15181E',
    bgTrack: '#32353D',
    bgOverlay: '#B80B0D12',
    border: '#2E323B',
    borderSoft: '#3D424D',
    borderHi: '#7EA8F8',
    fg: '#E3E2E6',
    fgSub: '#C4C6D0',
    dim: '#8E9099',
    accent: '#A8C7FA',
    accentSoft: '#1F3760',
    accentText: '#062E6F',
    onAccentSoft: '#D3E3FD',
    btnSec: '#272B35',
    tertiary: '#7FCFB8',
    tertiarySoft: '#183830',
    onTertiarySoft: '#B6F2DF',
    ok: '#81C995',
    okSoft: '#173322',
    warn: '#F6C86E',
    warnSoft: '#332914',
    err: '#F2B8B5',
    errSoft: '#4A1B1A',
    info: '#A8C7FA',
    infoSoft: '#1F3760'
  },
  {
    id: 'teal',
    label: '薄荷青',
    swatch: '#7FCFB8',
    isDark: true,
    bgRoot: '#101414',
    bgDock: '#171D1D',
    bgCard: '#1C2222',
    bgCardAlt: '#252D2D',
    bgInput: '#141919',
    bgTrack: '#303838',
    bgOverlay: '#B80A0E0E',
    border: '#2B3434',
    borderSoft: '#3A4646',
    borderHi: '#6BC2AA',
    fg: '#E0E5E4',
    fgSub: '#BFC9C7',
    dim: '#889492',
    accent: '#7FCFB8',
    accentSoft: '#193B33',
    accentText: '#033026',
    onAccentSoft: '#BCEFE0',
    btnSec: '#252E2E',
    tertiary: '#9CC6F2',
    tertiarySoft: '#1D334A',
    onTertiarySoft: '#CCE4FF',
    ok: '#81C995',
    okSoft: '#173322',
    warn: '#F6C86E',
    warnSoft: '#332914',
    err: '#F2B8B5',
    errSoft: '#4A1B1A',
    info: '#7FCFB8',
    infoSoft: '#193B33'
  },
  {
    id: 'violet',
    label: '暮光紫',
    swatch: '#D0BCFF',
    isDark: true,
    bgRoot: '#131218',
    bgDock: '#1B1922',
    bgCard: '#201E28',
    bgCardAlt: '#2A2734',
    bgInput: '#17151D',
    bgTrack: '#363242',
    bgOverlay: '#B80C0B12',
    border: '#322E3E',
    borderSoft: '#433E52',
    borderHi: '#B69DF8',
    fg: '#E6E1EB',
    fgSub: '#C9C3D3',
    dim: '#928C9E',
    accent: '#D0BCFF',
    accentSoft: '#382B5C',
    accentText: '#2A175E',
    onAccentSoft: '#EADDFF',
    btnSec: '#2B2836',
    tertiary: '#8FD4C0',
    tertiarySoft: '#1C3B33',
    onTertiarySoft: '#C2F2E3',
    ok: '#81C995',
    okSoft: '#173322',
    warn: '#F6C86E',
    warnSoft: '#332914',
    err: '#F2B8B5',
    errSoft: '#4A1B1A',
    info: '#D0BCFF',
    infoSoft: '#382B5C'
  },
  {
    id: 'slate',
    label: '极简灰',
    swatch: '#C4C7CE',
    isDark: true,
    bgRoot: '#121315',
    bgDock: '#1A1B1E',
    bgCard: '#1F2024',
    bgCardAlt: '#292B30',
    bgInput: '#16171A',
    bgTrack: '#35373D',
    bgOverlay: '#B80A0B0D',
    border: '#303238',
    borderSoft: '#41444C',
    borderHi: '#9EA3AE',
    fg: '#E6E7EA',
    fgSub: '#BFC2C9',
    dim: '#8A8D94',
    accent: '#D2D6DF',
    accentSoft: '#323640',
    accentText: '#14161A',
    onAccentSoft: '#ECEFF5',
    btnSec: '#292C33',
    tertiary: '#8FC7B8',
    tertiarySoft: '#1E352F',
    onTertiarySoft: '#C4ECE1',
    ok: '#81C995',
    okSoft: '#173322',
    warn: '#F6C86E',
    warnSoft: '#332914',
    err: '#F2B8B5',
    errSoft: '#4A1B1A',
    info: '#B8C4D8',
    infoSoft: '#2A303B'
  },
  {
    id: 'light',
    label: '浅色',
    swatch: '#1A73E8',
    isDark: false,
    bgRoot: '#F3F5F9',
    bgDock: '#FFFFFF',
    bgCard: '#FFFFFF',
    bgCardAlt: '#EEF1F7',
    bgInput: '#E7EBF2',
    bgTrack: '#D5DCE6',
    bgOverlay: '#800F172A',
    border: '#DCE1EB',
    borderSoft: '#C5CDD9',
    borderHi: '#1A73E8',
    fg: '#1A1C20',
    fgSub: '#4A5160',
    dim: '#757D8E',
    accent: '#1A73E8',
    accentSoft: '#DCE9FC',
    accentText: '#FFFFFF',
    onAccentSoft: '#0B479C',
    btnSec: '#E8EDF5',
    tertiary: '#0F766E',
    tertiarySoft: '#D5F0EC',
    onTertiarySoft: '#094E49',
    ok: '#188038',
    okSoft: '#D7F2DF',
    warn: '#B06000',
    warnSoft: '#FCE8C5',
    err: '#C5221F',
    errSoft: '#FADBD8',
    info: '#1A73E8',
    infoSoft: '#DCE9FC'
  }
];

export const RADIUS_PRESETS: RadiusTokens[] = [
  { id: 'sharp', label: '极低', card: 4, item: 3, btn: 4, chip: 2, modal: 6, input: 3 },
  { id: 'compact', label: '适中', card: 10, item: 8, btn: 8, chip: 6, modal: 14, input: 8 },
  { id: 'rounded', label: '柔和', card: 18, item: 12, btn: 16, chip: 8, modal: 24, input: 12 }
];

export function getThemePalette(themeId: string): ThemePalette {
  for (let i = 0; i < THEME_PRESETS.length; i++) {
    if (THEME_PRESETS[i].id === themeId) {
      return THEME_PRESETS[i];
    }
  }
  return THEME_PRESETS[0];
}

export function getRadiusTokens(radiusId: string): RadiusTokens {
  for (let i = 0; i < RADIUS_PRESETS.length; i++) {
    if (RADIUS_PRESETS[i].id === radiusId) {
      return RADIUS_PRESETS[i];
    }
  }
  return RADIUS_PRESETS[0];
}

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
