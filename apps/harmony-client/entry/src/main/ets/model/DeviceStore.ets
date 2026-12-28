import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

export class SavedComputer {
  pubKey: string = '';
  name: string = '';
  endpoint: string = '';
  deviceID: string = '';
  relayUrl: string = '';
  roomId: string = '';
  lastConnected: number = 0;

  constructor(
    pubKey: string,
    name: string,
    endpoint: string,
    deviceID: string,
    lastConnected: number,
    relayUrl: string = '',
    roomId: string = ''
  ) {
    this.pubKey = pubKey;
    this.name = name;
    this.endpoint = endpoint;
    this.deviceID = deviceID;
    this.lastConnected = lastConnected;
    this.relayUrl = relayUrl;
    const cleanDevId = deviceID.replace(/\s+/g, '').toLowerCase();
    this.roomId = roomId ? roomId.replace(/\s+/g, '').toLowerCase() : cleanDevId;
  }
}

export class ParsedInvite {
  endpoint: string = '';
  code: string = '';
  relayUrl: string = '';
  roomId: string = '';

  constructor(endpoint: string, code: string, relayUrl: string = '', roomId: string = '') {
    this.endpoint = endpoint;
    this.code = code;
    this.relayUrl = relayUrl;
    this.roomId = roomId;
  }
}

const PREF_NAME = 'luxian_devices_v1';
const KEY_LIST = 'saved_computers';
const KEY_SEED = 'client_seed_hex';

export class DeviceStore {
  static getSeedHexSync(ctx: common.Context): string {
    try {
      const pref = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      return String(pref.getSync(KEY_SEED, '') ?? '').trim().toLowerCase();
    } catch {
      return '';
    }
  }

  static saveSeedHexSync(ctx: common.Context, hex: string): void {
    const clean = hex.trim().toLowerCase();
    if (clean.length !== 64) {
      return;
    }
    try {
      const pref = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      pref.putSync(KEY_SEED, clean);
      pref.flush().catch(() => {});
    } catch {}
  }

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
        const devId = String(it['deviceID'] ?? '');
        const relayUrl = String(it['relayUrl'] ?? '');
        const roomId = String(it['roomId'] ?? '') || devId.replace(/\s+/g, '').toLowerCase();
        if (pub.length === 64 && (ep.length > 0 || roomId.length > 0)) {
          list.push(new SavedComputer(
            pub,
            String(it['name'] ?? (ep || roomId)),
            ep,
            devId,
            Number(it['lastConnected'] ?? 0),
            relayUrl,
            roomId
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
        const prev = list[i];
        list[i] = new SavedComputer(
          key,
          dev.name || prev.name || dev.endpoint,
          dev.endpoint || prev.endpoint,
          dev.deviceID || prev.deviceID,
          Date.now(),
          dev.relayUrl || prev.relayUrl,
          dev.roomId || prev.roomId
        );
        updated = true;
        break;
      }
    }
    if (!updated) {
      list.unshift(new SavedComputer(
        key,
        dev.name || dev.endpoint || dev.roomId,
        dev.endpoint,
        dev.deviceID,
        Date.now(),
        dev.relayUrl,
        dev.roomId
      ));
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

  static isRoomId(raw: string): boolean {
    const compact = raw.replace(/\s+/g, '').toLowerCase();
    return /^[0-9a-f]{16}$/.test(compact);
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
    const hashIdx = text.indexOf('#');
    if (hashIdx > 0) {
      const left = text.substring(0, hashIdx);
      const right = text.substring(hashIdx + 1);
      const endpoint = DeviceStore.normalizeEndpoint(left);
      if (right.includes('=')) {
        let code = '';
        let relayUrl = '';
        let roomId = '';
        const pairs = right.split('&');
        for (let i = 0; i < pairs.length; i++) {
          const eq = pairs[i].indexOf('=');
          if (eq <= 0) {
            continue;
          }
          const k = pairs[i].substring(0, eq);
          const v = decodeURIComponent(pairs[i].substring(eq + 1));
          if (k === 'code') {
            code = v.trim();
          } else if (k === 'relay') {
            relayUrl = v.trim();
          } else if (k === 'room') {
            roomId = v.trim().toLowerCase();
          }
        }
        return new ParsedInvite(endpoint, code, relayUrl, roomId);
      }
      return new ParsedInvite(endpoint, right.trim());
    }
    return new ParsedInvite(DeviceStore.normalizeEndpoint(text), '');
  }

  static isPrivateLANHost(urlStr: string): boolean {
    const ep = DeviceStore.normalizeEndpoint(urlStr);
    const colon = ep.indexOf(':');
    const host = colon >= 0 ? ep.substring(0, colon) : ep;
    if (host === '127.0.0.1' || host === 'luxian.local') {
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
