import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';

// The credentials belong to this phone. Never include them in the invite,
// the saved computer record, an HTTP URL or an MQTT signalling message.
export class RelayProfile {
  urls: string = '';
  username: string = '';
  credential: string = '';

  private static key(): asset.AssetMap {
    const key: asset.AssetMap = new Map();
    key.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto('luxian-phone-relay-v1'));
    return key;
  }

  static save(url: string, user: string, password: string): boolean {
    const profile = new RelayProfile();
    profile.urls = url.trim();
    profile.username = user.trim();
    profile.credential = password;
    if (!/^turns?:[a-zA-Z0-9.-]+:[0-9]{1,5}(\?transport=tcp)?$/.test(profile.urls) ||
      profile.username.length === 0 || password.length === 0) {
      return false;
    }
    const port = Number(profile.urls.split('?')[0].split(':')[2]);
    if (port <= 0 || port > 65535) {
      return false;
    }
    try {
      const data = RelayProfile.key();
      data.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(JSON.stringify(profile)));
      data.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
      data.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
      asset.addSync(data);
      return true;
    } catch {
      return false;
    }
  }

  static clear(): boolean {
    try {
      asset.removeSync(RelayProfile.key());
      return true;
    } catch {
      return false;
    }
  }

  static read(): string {
    try {
      const key = RelayProfile.key();
      key.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
      const rows = asset.querySync(key);
      if (rows.length > 0) {
        const raw = rows[0].get(asset.Tag.SECRET) as Uint8Array;
        return util.TextDecoder.create('utf-8').decodeToString(raw);
      }
    } catch {}
    return '';
  }
}
