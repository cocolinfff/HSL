import { ConfigurationConstant } from '@kit.AbilityKit';

// Paired Light/Dark theme palettes & corner radius presets for HSL.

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

export const CRIMSON_LIGHT: ThemePalette = {
  id: 'crimson',
  label: '鸿蒙绯红',
  swatch: '#CF0A2C',
  isDark: false,
  bgRoot: '#F7F5F6',
  bgDock: '#FFFFFF',
  bgCard: '#FFFFFF',
  bgCardAlt: '#F2EEF0',
  bgInput: '#ECE7EA',
  bgTrack: '#DED7DC',
  bgOverlay: '#80121318',
  border: '#E5DFE3',
  borderSoft: '#D5CDD3',
  borderHi: '#CF0A2C',
  fg: '#18181B',
  fgSub: '#52525B',
  dim: '#71717A',
  accent: '#CF0A2C',
  accentSoft: '#FCE8EC',
  accentText: '#FFFFFF',
  onAccentSoft: '#A30622',
  btnSec: '#EFEAEC',
  tertiary: '#E62E4D',
  tertiarySoft: '#FDECEF',
  onTertiarySoft: '#9E0823',
  ok: '#15803D',
  okSoft: '#DCFCE7',
  warn: '#B45309',
  warnSoft: '#FEF3C7',
  err: '#CF0A2C',
  errSoft: '#FCE8EC',
  info: '#0F62FE',
  infoSoft: '#E5EEFF'
};

export const CRIMSON_DARK: ThemePalette = {
  id: 'crimson',
  label: '鸿蒙绯红',
  swatch: '#FF3B5C',
  isDark: true,
  bgRoot: '#121318',
  bgDock: '#1B1D24',
  bgCard: '#1B1D24',
  bgCardAlt: '#242731',
  bgInput: '#15171D',
  bgTrack: '#313543',
  bgOverlay: '#B80A0B0F',
  border: '#2B2F3B',
  borderSoft: '#3A3F4E',
  borderHi: '#FF3B5C',
  fg: '#F4F4F6',
  fgSub: '#C5C8D4',
  dim: '#8B90A0',
  accent: '#FF3B5C',
  accentSoft: '#441724',
  accentText: '#FFFFFF',
  onAccentSoft: '#FFE8EC',
  btnSec: '#262934',
  tertiary: '#E01E3F',
  tertiarySoft: '#35151E',
  onTertiarySoft: '#FFE0E6',
  ok: '#5CD68D',
  okSoft: '#163424',
  warn: '#F6C86E',
  warnSoft: '#362B14',
  err: '#FF6B81',
  errSoft: '#421821',
  info: '#70A8FF',
  infoSoft: '#1A2D4D'
};

const BLUE_LIGHT: ThemePalette = {
  id: 'blue',
  label: '晴空蓝',
  swatch: '#0F62FE',
  isDark: false,
  bgRoot: '#F4F6FA',
  bgDock: '#FFFFFF',
  bgCard: '#FFFFFF',
  bgCardAlt: '#EDF1F7',
  bgInput: '#E6EBF3',
  bgTrack: '#D4DCE8',
  bgOverlay: '#800F172A',
  border: '#DCE2EC',
  borderSoft: '#C6CFDC',
  borderHi: '#0F62FE',
  fg: '#161922',
  fgSub: '#475063',
  dim: '#6E778A',
  accent: '#0F62FE',
  accentSoft: '#E3ECFF',
  accentText: '#FFFFFF',
  onAccentSoft: '#0943B3',
  btnSec: '#EAEFF7',
  tertiary: '#0F766E',
  tertiarySoft: '#DDF3EF',
  onTertiarySoft: '#09504A',
  ok: '#15803D',
  okSoft: '#DCFCE7',
  warn: '#B45309',
  warnSoft: '#FEF3C7',
  err: '#C5221F',
  errSoft: '#FADBD8',
  info: '#0F62FE',
  infoSoft: '#E3ECFF'
};

const TEAL_LIGHT: ThemePalette = {
  id: 'teal',
  label: '薄荷青',
  swatch: '#0D9488',
  isDark: false,
  bgRoot: '#F3F7F6',
  bgDock: '#FFFFFF',
  bgCard: '#FFFFFF',
  bgCardAlt: '#EBF2F0',
  bgInput: '#E3ECEA',
  bgTrack: '#CFE0DD',
  bgOverlay: '#800B1716',
  border: '#D7E4E1',
  borderSoft: '#BFD2CE',
  borderHi: '#0D9488',
  fg: '#141D1C',
  fgSub: '#435855',
  dim: '#6B827E',
  accent: '#0D9488',
  accentSoft: '#DCF5F1',
  accentText: '#FFFFFF',
  onAccentSoft: '#075E56',
  btnSec: '#E8F1EF',
  tertiary: '#1D6FD8',
  tertiarySoft: '#E2EEFD',
  onTertiarySoft: '#124991',
  ok: '#15803D',
  okSoft: '#DCFCE7',
  warn: '#B45309',
  warnSoft: '#FEF3C7',
  err: '#C5221F',
  errSoft: '#FADBD8',
  info: '#0D9488',
  infoSoft: '#DCF5F1'
};

const VIOLET_LIGHT: ThemePalette = {
  id: 'violet',
  label: '暮光紫',
  swatch: '#7C3AED',
  isDark: false,
  bgRoot: '#F6F4FA',
  bgDock: '#FFFFFF',
  bgCard: '#FFFFFF',
  bgCardAlt: '#EFEBF7',
  bgInput: '#E8E3F3',
  bgTrack: '#D8D0E8',
  bgOverlay: '#80151124',
  border: '#E1DBEE',
  borderSoft: '#CDC3E0',
  borderHi: '#7C3AED',
  fg: '#1A1624',
  fgSub: '#4E4663',
  dim: '#756C8C',
  accent: '#7C3AED',
  accentSoft: '#EDE5FF',
  accentText: '#FFFFFF',
  onAccentSoft: '#531FB3',
  btnSec: '#EEEAF7',
  tertiary: '#0D9488',
  tertiarySoft: '#DCF5F1',
  onTertiarySoft: '#075E56',
  ok: '#15803D',
  okSoft: '#DCFCE7',
  warn: '#B45309',
  warnSoft: '#FEF3C7',
  err: '#C5221F',
  errSoft: '#FADBD8',
  info: '#7C3AED',
  infoSoft: '#EDE5FF'
};

const SLATE_LIGHT: ThemePalette = {
  id: 'slate',
  label: '极简灰',
  swatch: '#475569',
  isDark: false,
  bgRoot: '#F4F5F7',
  bgDock: '#FFFFFF',
  bgCard: '#FFFFFF',
  bgCardAlt: '#ECEEF2',
  bgInput: '#E4E7EC',
  bgTrack: '#D1D6DF',
  bgOverlay: '#80111318',
  border: '#DCDEE5',
  borderSoft: '#C6CAD4',
  borderHi: '#475569',
  fg: '#17191E',
  fgSub: '#4B5160',
  dim: '#707787',
  accent: '#334155',
  accentSoft: '#E4E8EE',
  accentText: '#FFFFFF',
  onAccentSoft: '#1E293B',
  btnSec: '#EAEDF2',
  tertiary: '#0D9488',
  tertiarySoft: '#DCF5F1',
  onTertiarySoft: '#075E56',
  ok: '#15803D',
  okSoft: '#DCFCE7',
  warn: '#B45309',
  warnSoft: '#FEF3C7',
  err: '#C5221F',
  errSoft: '#FADBD8',
  info: '#334155',
  infoSoft: '#E4E8EE'
};

const BLUE_DARK: ThemePalette = {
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
};

const TEAL_DARK: ThemePalette = {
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
};

const VIOLET_DARK: ThemePalette = {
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
};

const SLATE_DARK: ThemePalette = {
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
};

interface ThemePair {
  id: string;
  light: ThemePalette;
  dark: ThemePalette;
}

const THEME_PAIRS: ThemePair[] = [
  { id: 'crimson', light: CRIMSON_LIGHT, dark: CRIMSON_DARK },
  { id: 'blue', light: BLUE_LIGHT, dark: BLUE_DARK },
  { id: 'teal', light: TEAL_LIGHT, dark: TEAL_DARK },
  { id: 'violet', light: VIOLET_LIGHT, dark: VIOLET_DARK },
  { id: 'slate', light: SLATE_LIGHT, dark: SLATE_DARK }
];

export const THEME_PRESETS: ThemePalette[] = [
  CRIMSON_DARK,
  BLUE_DARK,
  TEAL_DARK,
  VIOLET_DARK,
  SLATE_DARK
];

export const RADIUS_PRESETS: RadiusTokens[] = [
  { id: 'sharp', label: '极低', card: 4, item: 3, btn: 4, chip: 2, modal: 6, input: 3 },
  { id: 'compact', label: '适中', card: 10, item: 8, btn: 8, chip: 6, modal: 14, input: 8 },
  { id: 'rounded', label: '柔和', card: 18, item: 12, btn: 16, chip: 8, modal: 24, input: 12 }
];

export function resolveThemePalette(themeId: string, colorMode: number): ThemePalette {
  const isDark: boolean = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  const normalizedId: string = (themeId === 'light' || themeId.length === 0) ? 'crimson' : themeId;
  for (let i = 0; i < THEME_PAIRS.length; i++) {
    if (THEME_PAIRS[i].id === normalizedId) {
      return isDark ? THEME_PAIRS[i].dark : THEME_PAIRS[i].light;
    }
  }
  return isDark ? CRIMSON_DARK : CRIMSON_LIGHT;
}

export function getThemePalette(themeId: string): ThemePalette {
  const storedMode: number | undefined = AppStorage.get<number>('hslSystemColorMode');
  const mode: number = storedMode !== undefined ? storedMode : ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  return resolveThemePalette(themeId, mode);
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
