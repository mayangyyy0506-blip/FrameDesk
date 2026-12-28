import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

export const APP_NATIVE_VERSION = '0.1.0-alpha.10';
export const APP_NATIVE_CODE = 10010;

const PREF_OTA = 'luxian_ota_v1';
const KEY_OTA_VER = 'ota_version';
const DIRECT_MANIFEST = 'https://github.com/mayangyyy0506-blip/FrameDesk/releases/latest/download/luxian-mobile-ota.json';
const GITHUB_API_LATEST = 'https://api.github.com/repos/mayangyyy0506-blip/FrameDesk/releases/latest';

export class UpdateCheckResult {
  ok: boolean = false;
  currentVersion: string = APP_NATIVE_VERSION;
  latestVersion: string = APP_NATIVE_VERSION;
  hasHotUpdate: boolean = false;
  hasNativeUpdate: boolean = false;
  bundleUrl: string = '';
  hapUrl: string = '';
  notes: string = '';
  error: string = '';
}

export class UpdateManager {
  static async getCurrentVersion(ctx: common.Context): Promise<string> {
    try {
      const pref = await preferences.getPreferences(ctx, PREF_OTA);
      const saved = await pref.get(KEY_OTA_VER, '') as string;
      if (saved && UpdateManager.hasLocalBundle(ctx) && UpdateManager.compareVersion(saved, APP_NATIVE_VERSION) > 0) {
        return saved;
      }
    } catch {}
    return APP_NATIVE_VERSION;
  }

  static getLocalBundlePath(ctx: common.Context): string {
    return `${ctx.filesDir}/ota/index.html`;
  }

  static hasLocalBundle(ctx: common.Context): boolean {
    try {
      return fileIo.accessSync(UpdateManager.getLocalBundlePath(ctx));
    } catch {
      return false;
    }
  }

  static readLocalBundleIfNewer(ctx: common.Context): string {
    try {
      const path = UpdateManager.getLocalBundlePath(ctx);
      if (!fileIo.accessSync(path)) {
        return '';
      }
      return fileIo.readTextSync(path);
    } catch {
      return '';
    }
  }

  static async clearLocalBundle(ctx: common.Context): Promise<void> {
    try {
      const path = UpdateManager.getLocalBundlePath(ctx);
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
      const pref = await preferences.getPreferences(ctx, PREF_OTA);
      await pref.put(KEY_OTA_VER, APP_NATIVE_VERSION);
      await pref.flush();
    } catch {}
  }

  // Compare semver + prerelease like "0.1.0-alpha.10" vs "0.1.0-alpha.9"
  static compareVersion(a: string, b: string): number {
    const cleanA = a.trim().replace(/^v/i, '');
    const cleanB = b.trim().replace(/^v/i, '');
    if (cleanA === cleanB) {
      return 0;
    }
    const partsA = cleanA.split(/[.-]/);
    const partsB = cleanB.split(/[.-]/);
    const maxLen = Math.max(partsA.length, partsB.length);
    for (let i = 0; i < maxLen; i++) {
      const sa = partsA[i] ?? '0';
      const sb = partsB[i] ?? '0';
      const na = Number(sa);
      const nb = Number(sb);
      if (!Number.isNaN(na) && !Number.isNaN(nb)) {
        if (na !== nb) {
          return na > nb ? 1 : -1;
        }
      } else if (sa !== sb) {
        return sa > sb ? 1 : -1;
      }
    }
    return 0;
  }

  private static async httpGetText(url: string, timeoutMs: number = 15000): Promise<string> {
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        expectDataType: http.HttpDataType.STRING,
        header: {
          'User-Agent': 'LuXian-HarmonyOS/' + APP_NATIVE_VERSION,
          'Accept': 'application/json, text/html, */*'
        }
      });
      if (resp.responseCode >= 200 && resp.responseCode < 300) {
        return String(resp.result ?? '');
      }
      throw new Error(`HTTP ${resp.responseCode}`);
    } finally {
      req.destroy();
    }
  }

  static async checkForUpdate(ctx: common.Context): Promise<UpdateCheckResult> {
    const res = new UpdateCheckResult();
    res.currentVersion = await UpdateManager.getCurrentVersion(ctx);

    // 1. Try direct lightweight OTA manifest first
    try {
      const text = await UpdateManager.httpGetText(DIRECT_MANIFEST, 12000);
      const obj = JSON.parse(text) as Record<string, Object>;
      const ver = String(obj['version'] ?? '').replace(/^v/i, '');
      if (ver.length > 0) {
        res.ok = true;
        res.latestVersion = ver;
        res.bundleUrl = String(obj['bundleUrl'] ?? '');
        res.hapUrl = String(obj['hapUrl'] ?? '');
        res.notes = String(obj['notes'] ?? '');
        const nativeCode = Number(obj['nativeVersionCode'] ?? APP_NATIVE_CODE);
        res.hasHotUpdate = res.bundleUrl.length > 0 && UpdateManager.compareVersion(ver, res.currentVersion) > 0;
        res.hasNativeUpdate = res.hapUrl.length > 0 && nativeCode > APP_NATIVE_CODE;
        return res;
      }
    } catch {}

    // 2. Fallback to GitHub Releases API
    try {
      const text = await UpdateManager.httpGetText(GITHUB_API_LATEST, 15000);
      const obj = JSON.parse(text) as Record<string, Object>;
      const tag = String(obj['tag_name'] ?? '').replace(/^v/i, '');
      const body = String(obj['body'] ?? '');
      const assets = (obj['assets'] ?? []) as Array<Record<string, Object>>;
      let bundleUrl = '';
      let hapUrl = '';
      for (let i = 0; i < assets.length; i++) {
        const name = String(assets[i]['name'] ?? '');
        const dl = String(assets[i]['browser_download_url'] ?? '');
        if (name === 'LuXian-Mobile-OTA.html') {
          bundleUrl = dl;
        } else if (name === 'LuXian-HarmonyOS-unsigned.hap') {
          hapUrl = dl;
        }
      }
      res.ok = true;
      res.latestVersion = tag || res.currentVersion;
      res.bundleUrl = bundleUrl;
      res.hapUrl = hapUrl;
      res.notes = body.length > 180 ? (body.substring(0, 180) + '…') : body;
      res.hasHotUpdate = bundleUrl.length > 0 && UpdateManager.compareVersion(res.latestVersion, res.currentVersion) > 0;
      res.hasNativeUpdate = hapUrl.length > 0 && UpdateManager.compareVersion(res.latestVersion, APP_NATIVE_VERSION) > 0;
      return res;
    } catch (e) {
      res.ok = false;
      res.error = '暂无法连接 GitHub 检查更新，请确认手机网络通畅后重试';
      return res;
    }
  }

  static async applyHotUpdate(ctx: common.Context, bundleUrl: string, version: string): Promise<boolean> {
    if (!bundleUrl) {
      return false;
    }
    const html = await UpdateManager.httpGetText(bundleUrl, 25000);
    if (html.length < 4000 || !html.includes('LuXianCrypto') || !html.includes('<!DOCTYPE html>')) {
      return false;
    }
    const dir = `${ctx.filesDir}/ota`;
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir);
      }
    } catch {
      try {
        fileIo.mkdirSync(dir);
      } catch {}
    }
    const targetPath = UpdateManager.getLocalBundlePath(ctx);
    const file = fileIo.openSync(targetPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, html);
    } finally {
      fileIo.closeSync(file);
    }
    const pref = await preferences.getPreferences(ctx, PREF_OTA);
    await pref.put(KEY_OTA_VER, version.replace(/^v/i, ''));
    await pref.flush();
    return true;
  }
}
