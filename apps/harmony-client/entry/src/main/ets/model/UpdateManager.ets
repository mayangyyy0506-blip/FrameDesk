import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';

export const APP_NATIVE_VERSION = '0.1.0-alpha.37';
export const APP_NATIVE_CODE = 10037;

const PREF_OTA = 'luxian_ota_v1';
const KEY_OTA_VER = 'ota_version';

const MANIFEST_URLS: string[] = [
  'https://github.com/mayangyyy0506-blip/FrameDesk/releases/latest/download/luxian-mobile-ota.json',
  'https://cdn.jsdelivr.net/gh/mayangyyy0506-blip/FrameDesk@main/apps/mobile-web/version.json',
  'https://fastly.jsdelivr.net/gh/mayangyyy0506-blip/FrameDesk@main/apps/mobile-web/version.json'
];
const GITHUB_API_LATEST = 'https://api.github.com/repos/mayangyyy0506-blip/FrameDesk/releases/latest';

export class UpdateCheckResult {
  ok: boolean = false;
  currentVersion: string = APP_NATIVE_VERSION;
  latestVersion: string = APP_NATIVE_VERSION;
  hasHotUpdate: boolean = false;
  hasNativeUpdate: boolean = false;
  bundleUrl: string = '';
  bundleUrls: string[] = [];
  hapUrl: string = '';
  notes: string = '';
  error: string = '';
}

export class UpdateManager {
  static getOtaDir(ctx: common.Context): string {
    return `${ctx.filesDir}/ota`;
  }

  static getLocalBundlePath(ctx: common.Context): string {
    return `${ctx.filesDir}/ota/index.html`;
  }

  static getLocalVersionFilePath(ctx: common.Context): string {
    return `${ctx.filesDir}/ota/version.txt`;
  }

  static readSavedOtaVersionSync(ctx: common.Context): string {
    try {
      const p = UpdateManager.getLocalVersionFilePath(ctx);
      if (!fileIo.accessSync(p)) {
        return '';
      }
      return fileIo.readTextSync(p).trim().replace(/^v/i, '');
    } catch {
      return '';
    }
  }

  static async getCurrentVersion(ctx: common.Context): Promise<string> {
    const fileVer = UpdateManager.readSavedOtaVersionSync(ctx);
    if (fileVer && UpdateManager.hasLocalBundle(ctx) && UpdateManager.compareVersion(fileVer, APP_NATIVE_VERSION) > 0) {
      return fileVer;
    }
    try {
      const pref = await preferences.getPreferences(ctx, PREF_OTA);
      const saved = (await pref.get(KEY_OTA_VER, '') as string).trim().replace(/^v/i, '');
      if (saved && UpdateManager.hasLocalBundle(ctx) && UpdateManager.compareVersion(saved, APP_NATIVE_VERSION) > 0) {
        return saved;
      }
    } catch {}
    return APP_NATIVE_VERSION;
  }

  static hasLocalBundle(ctx: common.Context): boolean {
    try {
      return fileIo.accessSync(UpdateManager.getLocalBundlePath(ctx));
    } catch {
      return false;
    }
  }

  // Strictly return local OTA bundle ONLY when its version is newer than the installed .hap's built-in bundle!
  static readLocalBundleIfNewer(ctx: common.Context): string {
    try {
      const path = UpdateManager.getLocalBundlePath(ctx);
      if (!fileIo.accessSync(path)) {
        return '';
      }
      const savedVer = UpdateManager.readSavedOtaVersionSync(ctx);
      if (!savedVer || UpdateManager.compareVersion(savedVer, APP_NATIVE_VERSION) <= 0) {
        // Installed .hap is same or newer than old OTA cache — never serve stale OTA over new .hap!
        return '';
      }
      const html = fileIo.readTextSync(path);
      if (html.length < 4000 || !html.includes('LuXianCrypto')) {
        return '';
      }
      return html;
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
      const verPath = UpdateManager.getLocalVersionFilePath(ctx);
      if (fileIo.accessSync(verPath)) {
        fileIo.unlinkSync(verPath);
      }
      const pref = await preferences.getPreferences(ctx, PREF_OTA);
      await pref.put(KEY_OTA_VER, APP_NATIVE_VERSION);
      await pref.flush();
    } catch {}
  }

  // Compare semver + prerelease like "0.1.0-alpha.18" vs "0.1.0-alpha.15"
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

  private static async httpGetText(url: string, timeoutMs: number = 12000): Promise<string> {
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs,
        expectDataType: http.HttpDataType.STRING,
        header: {
          'User-Agent': 'LuXian-HarmonyOS/' + APP_NATIVE_VERSION,
          'Accept': 'application/json, text/html, */*',
          'Cache-Control': 'no-cache'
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

  private static async httpDownloadTextWithProgress(
    url: string,
    onProgress: (pct: number) => void,
    timeoutMs: number = 10000
  ): Promise<string> {
    const req = http.createHttp();
    const chunks: Uint8Array[] = [];
    let totalBytes = 0;
    try {
      req.on('dataReceive', (chunk: ArrayBuffer) => {
        if (chunk && chunk.byteLength > 0) {
          chunks.push(new Uint8Array(chunk));
          totalBytes += chunk.byteLength;
        }
      });
      req.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo) => {
        const rx = info.receiveSize > 0 ? info.receiveSize : totalBytes;
        const total = info.totalSize > 0 ? info.totalSize : Math.max(135000, rx + 8000);
        const rawPct = Math.min(99, Math.max(1, Math.round((rx * 100) / total)));
        onProgress(rawPct);
      });
      const code = await req.requestInStream(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 5500,
        readTimeout: timeoutMs,
        header: {
          'User-Agent': 'LuXian-HarmonyOS/' + APP_NATIVE_VERSION,
          'Accept': 'text/html, */*',
          'Cache-Control': 'no-cache',
          'Connection': 'close'
        }
      });
      if (code < 200 || code >= 300 || totalBytes === 0) {
        throw new Error(`HTTP ${code}`);
      }
      const merged = new Uint8Array(totalBytes);
      let offset = 0;
      for (let i = 0; i < chunks.length; i++) {
        merged.set(chunks[i], offset);
        offset += chunks[i].byteLength;
      }
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeToString(merged);
    } finally {
      try { req.off('dataReceive'); } catch {}
      try { req.off('dataReceiveProgress'); } catch {}
      req.destroy();
    }
  }

  private static buildCandidateBundleUrls(ver: string, primaryUrl: string, extras: string[]): string[] {
    const cleanVer = ver.replace(/^v/i, '');
    const list: string[] = [];
    const pushUnique = (u: string) => {
      const trimmed = (u || '').trim();
      if (trimmed.length > 0 && !list.includes(trimmed)) {
        list.push(trimmed);
      }
    };
    // Prefer tag-pinned China-accessible CDN URLs first for fast, zero-VPN 5G downloads!
    if (cleanVer.length > 0) {
      pushUnique(`https://cdn.jsdelivr.net/gh/mayangyyy0506-blip/FrameDesk@v${cleanVer}/apps/mobile-web/index.html`);
      pushUnique(`https://fastly.jsdelivr.net/gh/mayangyyy0506-blip/FrameDesk@v${cleanVer}/apps/mobile-web/index.html`);
    }
    pushUnique(primaryUrl);
    for (let i = 0; i < extras.length; i++) {
      pushUnique(extras[i]);
    }
    pushUnique('https://github.com/mayangyyy0506-blip/FrameDesk/releases/latest/download/LuXian-Mobile-OTA.html');
    return list;
  }

  static async checkForUpdate(ctx: common.Context): Promise<UpdateCheckResult> {
    const res = new UpdateCheckResult();
    res.currentVersion = await UpdateManager.getCurrentVersion(ctx);

    // 1. Try multi-source manifests (GitHub Latest Release + jsDelivr China CDN + Fastly CDN)
    const bust = `?t=${Date.now()}`;
    for (let i = 0; i < MANIFEST_URLS.length; i++) {
      try {
        const url = MANIFEST_URLS[i].includes('jsdelivr') ? (MANIFEST_URLS[i] + bust) : MANIFEST_URLS[i];
        const text = await UpdateManager.httpGetText(url, 8000);
        const obj = JSON.parse(text) as Record<string, Object>;
        const ver = String(obj['version'] ?? '').replace(/^v/i, '');
        if (ver.length > 0) {
          const primaryBundle = String(obj['bundleUrl'] ?? '');
          const rawExtras: Object | undefined = obj['fallbackBundleUrls'];
          const extras: string[] = [];
          if (Array.isArray(rawExtras)) {
            const arr = rawExtras as Array<Object>;
            for (let j = 0; j < arr.length; j++) {
              extras.push(String(arr[j]));
            }
          }
          res.ok = true;
          res.latestVersion = ver;
          res.bundleUrls = UpdateManager.buildCandidateBundleUrls(ver, primaryBundle, extras);
          res.bundleUrl = res.bundleUrls.length > 0 ? res.bundleUrls[0] : primaryBundle;
          res.hapUrl = String(obj['hapUrl'] ?? '');
          res.notes = String(obj['notes'] ?? '');
          const nativeCode = Number(obj['nativeVersionCode'] ?? APP_NATIVE_CODE);
          res.hasHotUpdate = res.bundleUrls.length > 0 && UpdateManager.compareVersion(ver, res.currentVersion) > 0;
          res.hasNativeUpdate = res.hapUrl.length > 0 && nativeCode > APP_NATIVE_CODE;
          return res;
        }
      } catch {}
    }

    // 2. Fallback to GitHub Releases API
    try {
      const text = await UpdateManager.httpGetText(GITHUB_API_LATEST, 12000);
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
      res.bundleUrls = UpdateManager.buildCandidateBundleUrls(res.latestVersion, bundleUrl, []);
      res.bundleUrl = res.bundleUrls.length > 0 ? res.bundleUrls[0] : bundleUrl;
      res.hapUrl = hapUrl;
      res.notes = body.length > 180 ? (body.substring(0, 180) + '…') : body;
      res.hasHotUpdate = res.bundleUrls.length > 0 && UpdateManager.compareVersion(res.latestVersion, res.currentVersion) > 0;
      res.hasNativeUpdate = hapUrl.length > 0 && UpdateManager.compareVersion(res.latestVersion, APP_NATIVE_VERSION) > 0;
      return res;
    } catch {
      res.ok = false;
      res.error = '暂无法连接更新服务器，请检查手机网络后点右上角「联网更新」重试';
      return res;
    }
  }

  static async applyHotUpdate(
    ctx: common.Context,
    bundleUrls: string[],
    version: string,
    onProgress?: (pct: number, stage: string) => void
  ): Promise<boolean> {
    if (!bundleUrls || bundleUrls.length === 0) {
      return false;
    }
    const cleanVer = version.trim().replace(/^v/i, '');
    let html = '';
    for (let i = 0; i < bundleUrls.length; i++) {
      const url = bundleUrls[i];
      if (!url) {
        continue;
      }
      try {
        if (onProgress) {
          onProgress(15, `正在下载更新 v${cleanVer}（线路 ${i + 1}/${bundleUrls.length}）…`);
        }
        const downloaded = await UpdateManager.httpDownloadTextWithProgress(url, (dlPct: number) => {
          if (onProgress) {
            // Map download 0..100% into overall 15..90%
            const overall = Math.min(90, 15 + Math.round((dlPct * 75) / 100));
            onProgress(overall, `正在下载更新 v${cleanVer}… ${overall}%`);
          }
        });
        if (downloaded.length >= 4000 && downloaded.includes('LuXianCrypto') && downloaded.includes('<!DOCTYPE html>') && downloaded.trim().endsWith('</html>') && downloaded.includes('window.__luxianImmediateExit')) {
          html = downloaded;
          break;
        }
      } catch {}
    }
    if (html.length === 0) {
      return false;
    }

    if (onProgress) {
      onProgress(95, `正在校验并安装 v${cleanVer}…`);
    }
    const dir = UpdateManager.getOtaDir(ctx);
    try {
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir);
      }
    } catch {
      try {
        fileIo.mkdirSync(dir);
      } catch {}
    }
    const tmpPath = `${dir}/index.html.tmp`;
    const targetPath = UpdateManager.getLocalBundlePath(ctx);
    const verPath = UpdateManager.getLocalVersionFilePath(ctx);

    const file = fileIo.openSync(tmpPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, html);
    } finally {
      fileIo.closeSync(file);
    }
    // Verify the complete staged file before replacing the last usable bundle.
    if (fileIo.readTextSync(tmpPath) !== html) {
      return false;
    }
    const stagedVersion = verPath + '.tmp';
    const vf = fileIo.openSync(stagedVersion, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(vf.fd, cleanVer);
    } finally {
      fileIo.closeSync(vf);
    }

    fileIo.renameSync(tmpPath, targetPath);
    fileIo.renameSync(stagedVersion, verPath);
    try {
      const pref = await preferences.getPreferences(ctx, PREF_OTA);
      await pref.put(KEY_OTA_VER, cleanVer);
      await pref.flush();
    } catch {}

    if (onProgress) {
      onProgress(100, `✅ 已自动更新至最新版 v${cleanVer}！`);
    }
    return true;
  }
}
