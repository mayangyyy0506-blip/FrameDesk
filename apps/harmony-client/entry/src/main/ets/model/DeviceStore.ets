import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

export class SavedComputer {
  pubKey: string = '';
  name: string = '';
  endpoint: string = '';
  deviceID: string = '';
  lastConnected: number = 0;

  constructor(pubKey: string, name: string, endpoint: string, deviceID: string, lastConnected: number) {
    this.pubKey = pubKey;
    this.name = name;
    this.endpoint = endpoint;
    this.deviceID = deviceID;
    this.lastConnected = lastConnected;
  }
}

export class ParsedInvite {
  endpoint: string = '';
  code: string = '';

  constructor(endpoint: string, code: string) {
    this.endpoint = endpoint;
    this.code = code;
  }
}

const PREF_NAME = 'luxian_devices_v1';
const KEY_LIST = 'saved_computers';

export class DeviceStore {
  static async load(ctx: common.Context): Promise<SavedComputer[]> {
    try {
      const pref = await preferences.getPreferences(ctx, PREF_NAME);
      const raw = await pref.get(KEY_LIST, '[]') as string;
      const arr = JSON.parse(raw) as Array<Record<string, Object>>;
      const list: SavedComputer[] = [];
      for (let i = 0; i < arr.length; i++) {
        const it = arr[i];
        const pub = String(it['pubKey'] ?? '').toLowerCase();
        const ep = String(it['endpoint'] ?? '');
        if (pub.length === 64 && ep.length > 0) {
          list.push(new SavedComputer(
            pub,
            String(it['name'] ?? ep),
            ep,
            String(it['deviceID'] ?? ''),
            Number(it['lastConnected'] ?? 0)
          ));
        }
      }
      list.sort((a, b) => b.lastConnected - a.lastConnected);
      return list;
    } catch {
      return [];
    }
  }

  static async upsert(ctx: common.Context, dev: SavedComputer): Promise<SavedComputer[]> {
    const list = await DeviceStore.load(ctx);
    const key = dev.pubKey.toLowerCase();
    let updated = false;
    for (let i = 0; i < list.length; i++) {
      if (list[i].pubKey === key) {
        list[i] = new SavedComputer(key, dev.name || dev.endpoint, dev.endpoint, dev.deviceID, Date.now());
        updated = true;
        break;
      }
    }
    if (!updated) {
      list.unshift(new SavedComputer(key, dev.name || dev.endpoint, dev.endpoint, dev.deviceID, Date.now()));
    }
    list.sort((a, b) => b.lastConnected - a.lastConnected);
    await DeviceStore.save(ctx, list);
    return list;
  }

  static async remove(ctx: common.Context, pubKey: string): Promise<SavedComputer[]> {
    const key = pubKey.toLowerCase();
    const list = (await DeviceStore.load(ctx)).filter((d: SavedComputer) => d.pubKey !== key);
    await DeviceStore.save(ctx, list);
    return list;
  }

  private static async save(ctx: common.Context, list: SavedComputer[]): Promise<void> {
    try {
      const pref = await preferences.getPreferences(ctx, PREF_NAME);
      await pref.put(KEY_LIST, JSON.stringify(list));
      await pref.flush();
    } catch {}
  }

  static normalizeEndpoint(raw: string): string {
    let s = raw.trim();
    if (s.startsWith('https://')) {
      s = s.substring(8);
    } else if (s.startsWith('http://')) {
      s = s.substring(7);
    }
    const slash = s.indexOf('/');
    if (slash >= 0) {
      s = s.substring(0, slash);
    }
    const hash = s.indexOf('#');
    if (hash >= 0) {
      s = s.substring(0, hash);
    }
    s = s.trim();
    if (s.length > 0 && !s.includes(':')) {
      s = s + ':47988';
    }
    return s;
  }

  static parseScannedQR(raw: string): ParsedInvite | null {
    const text = raw.trim();
    if (!text) {
      return null;
    }
    // Format 1: https://192.168.1.10:47988/mobile#code=0123456789abcdef0123
    const hashIdx = text.indexOf('#');
    if (hashIdx > 0) {
      const left = text.substring(0, hashIdx);
      const right = text.substring(hashIdx + 1);
      const endpoint = DeviceStore.normalizeEndpoint(left);
      if (right.startsWith('code=')) {
        const amp = right.indexOf('&');
        const code = (amp >= 0 ? right.substring(5, amp) : right.substring(5)).trim();
        return new ParsedInvite(endpoint, code);
      }
      // Format 2: 192.168.1.10:47988#0123456789abcdef...
      return new ParsedInvite(endpoint, right.trim());
    }
    return new ParsedInvite(DeviceStore.normalizeEndpoint(text), '');
  }

  static isPrivateLANHost(urlStr: string): boolean {
    const ep = DeviceStore.normalizeEndpoint(urlStr);
    const colon = ep.indexOf(':');
    const host = colon >= 0 ? ep.substring(0, colon) : ep;
    if (host === '127.0.0.1') {
      return true;
    }
    const parts = host.split('.');
    if (parts.length !== 4) {
      return false;
    }
    const a = Number(parts[0]);
    const b = Number(parts[1]);
    const c = Number(parts[2]);
    const d = Number(parts[3]);
    if ([a, b, c, d].some((n: number) => Number.isNaN(n) || n < 0 || n > 255)) {
      return false;
    }
    return a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31);
  }
}
