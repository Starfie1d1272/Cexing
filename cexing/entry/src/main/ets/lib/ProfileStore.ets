/*
 * ProfileStore.ets - 最小配置存储（Wave 1A 独立路径）
 * 使用独立目录 filesDir/profiles-v2/ 与全新结构，不读取、不迁移、也不删除旧版
 * filesDir/profiles/ 或 filesDir/profile-versions/ 沙箱数据。
 * 每个配置只维护当前快照与上一份可用快照（LKG），同目录临时文件原子替换。
 * UI 层零 libentry.so 依赖；完整解析校验统一在扩展内 Go 启动或热加载时完成。
 */
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { bundleManager, common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { Logger } from './Logger';
import { SubscriptionInfo } from './SubscriptionInfo';
import { ImportFailure, ImportFailures } from './ImportFailure';
import { suggestProfileName, profileNameFromUrl } from './ProfileName';
import { BoundedFileReader, IMPORT_CONFIG_BYTES, CORE_CONFIG_BYTES } from './BoundedFileReader';

const TAG = 'profileStore';
const STORE_DIR = 'profiles-v2';
const ITEMS_DIR = 'items';
const INDEX_FILE = 'index.json';

export type ProfileStrategy = 'auto' | 'smart' | 'original';
export type ResolvedStrategy = 'smart' | 'original';
export type AiPolicyMode = 'auto' | 'fixed' | 'paused';

export interface AiServiceOverrides {
  openai?: string;
  claude?: string;
  gemini?: string;
}

export interface AiPolicy {
  mode: AiPolicyMode;
  fixedProxy?: string;
  serviceOverrides?: AiServiceOverrides;
}

export interface ProfileRoutingConfig {
  strategy: ProfileStrategy;
  aiPolicy: AiPolicy;
  manualOnlyProxies: string[];
}

export interface ProfileMeta {
  file: string;
  name: string;
  size: number;
  mtime: number;
  active: boolean;
  verified?: boolean;
  strategy?: ProfileStrategy;
}

/** 订阅流量信息（来自 HTTP 响应头 subscription-userinfo） */
export interface SubValidity {
  upload: boolean;
  download: boolean;
  total: boolean;
  expire: boolean;
  header: string;
  fetchedAt: number;
}

export interface SubInfo {
  upload: number;
  download: number;
  total: number;
  expire: number;
  validity?: SubValidity;
}

export interface ProfileMetaExt {
  origin: string;
  sub: SubInfo;
  updatedAt: number;
}

export interface ProfileUpdateState {
  id: string;
  attemptedAt: number;
  succeededAt: number;
  failedAt: number;
  retryAt: number;
}

export interface DownloadedProfile {
  content: string;
  meta: ProfileMetaExt;
}

interface StoredProfileRecord {
  name: string;
  meta: ProfileMetaExt;
  verified: boolean;
  hasLkg: boolean;
  size: number;
  mtime: number;
  updateState: ProfileUpdateState;
  strategy?: ProfileStrategy;
  aiPolicy?: AiPolicy;
  manualOnlyProxies?: string[];
}

interface StoreIndex {
  schema: number;
  active: string;
  profiles: Record<string, StoredProfileRecord>;
}

export namespace ProfileStore {
  let pendingImports: string[] = [];

  function rootDir(context: common.Context): string {
    return `${context.filesDir}/${STORE_DIR}`;
  }

  function itemsDir(context: common.Context): string {
    return `${rootDir(context)}/${ITEMS_DIR}`;
  }

  function ensureDirs(context: common.Context): string {
    const d = itemsDir(context);
    if (!fileIo.accessSync(d)) {
      fileIo.mkdirSync(d, true);
    }
    return d;
  }

  function indexPath(context: common.Context): string {
    return `${rootDir(context)}/${INDEX_FILE}`;
  }

  function itemPath(context: common.Context, file: string): string {
    assertValidFile(file);
    return `${ensureDirs(context)}/${file}`;
  }

  function lkgPath(context: common.Context, file: string): string {
    assertValidFile(file);
    return `${ensureDirs(context)}/${file}.lkg`;
  }

  function assertValidFile(file: string): void {
    if (!/^[^/\\\u0000-\u001f]{1,128}\.ya?ml$/i.test(file)) {
      throw new Error('无效的配置文件名');
    }
  }

  function emptyIndex(): StoreIndex {
    return { schema: 2, active: '', profiles: {} };
  }

  function readIndex(context: common.Context): StoreIndex {
    ensureDirs(context);
    const p = indexPath(context);
    if (!fileIo.accessSync(p)) { return emptyIndex(); }
    try {
      const raw = fileIo.readTextSync(p);
      if (raw.trim().length === 0) { return emptyIndex(); }
      const parsed = JSON.parse(raw) as StoreIndex;
      if (parsed.schema !== 2 || typeof parsed.active !== 'string' ||
        parsed.profiles === null || typeof parsed.profiles !== 'object') {
        Logger.warn(TAG, 'invalid v2 index schema, treating as empty');
        return emptyIndex();
      }
      return parsed;
    } catch (_) {
      Logger.warn(TAG, 'readIndex failed');
      return emptyIndex();
    }
  }

  function writeIndex(context: common.Context, idx: StoreIndex): void {
    ensureDirs(context);
    atomicText(indexPath(context), JSON.stringify(idx));
  }

  function writeBytesSync(fd: number, data: Uint8Array): void {
    let offset = 0;
    while (offset < data.byteLength) {
      const count = fileIo.writeSync(fd, data.buffer.slice(offset) as ArrayBuffer, { offset: offset });
      if (!Number.isInteger(count) || count <= 0 || count > data.byteLength - offset) {
        throw new ImportFailure('storage', 'write');
      }
      offset += count;
    }
  }

  function closeFileSync(opened: fileIo.File): void {
    try { fileIo.closeSync(opened); }
    catch (_) {
      try { fileIo.closeSync(opened); } catch (_) { throw new ImportFailure('storage', 'rollback'); }
      throw new ImportFailure('storage', 'close');
    }
  }

  function atomicText(path: string, content: string): void {
    const temp = `${path}.pending-${util.generateRandomUUID(true)}`;
    const data = util.TextEncoder.create('utf-8').encodeInto(content);
    const f = fileIo.openSync(temp, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      writeBytesSync(f.fd, data);
      fileIo.fsyncSync(f.fd);
    } finally {
      closeFileSync(f);
    }
    try {
      fileIo.moveFileSync(temp, path);
    } catch (_) {
      try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (_) {}
      throw new Error('保存配置文件失败');
    }
  }

  function normalizeStrategy(value: string | undefined): ProfileStrategy {
    if (value === 'auto' || value === 'smart' || value === 'original') {
      return value;
    }
    return 'original';
  }

  function cloneAiPolicy(policy: AiPolicy | undefined): AiPolicy {
    if (policy === undefined || policy === null) {
      return { mode: 'auto' };
    }
    const mode: AiPolicyMode = (policy.mode === 'fixed' || policy.mode === 'paused') ? policy.mode : 'auto';
    const out: AiPolicy = { mode: mode };
    if (typeof policy.fixedProxy === 'string' && policy.fixedProxy.trim().length > 0) {
      out.fixedProxy = policy.fixedProxy.trim();
    }
    if (policy.serviceOverrides !== undefined && policy.serviceOverrides !== null) {
      const overrides: AiServiceOverrides = {};
      let hasAny = false;
      if (typeof policy.serviceOverrides.openai === 'string' && policy.serviceOverrides.openai.trim().length > 0) {
        overrides.openai = policy.serviceOverrides.openai.trim();
        hasAny = true;
      }
      if (typeof policy.serviceOverrides.claude === 'string' && policy.serviceOverrides.claude.trim().length > 0) {
        overrides.claude = policy.serviceOverrides.claude.trim();
        hasAny = true;
      }
      if (typeof policy.serviceOverrides.gemini === 'string' && policy.serviceOverrides.gemini.trim().length > 0) {
        overrides.gemini = policy.serviceOverrides.gemini.trim();
        hasAny = true;
      }
      if (hasAny) {
        out.serviceOverrides = overrides;
      }
    }
    return out;
  }

  function sanitizeManualOnlyList(list: string[] | undefined): string[] {
    if (!Array.isArray(list)) { return []; }
    const out: string[] = [];
    for (const item of list) {
      if (typeof item === 'string') {
        const trimmed = item.trim();
        if (trimmed.length > 0 && out.indexOf(trimmed) < 0) {
          out.push(trimmed);
        }
      }
    }
    return out;
  }

  export function list(context: common.Context): ProfileMeta[] {
    const idx = readIndex(context);
    const out: ProfileMeta[] = [];
    for (const file of Object.keys(idx.profiles)) {
      const rec = idx.profiles[file];
      out.push({
        file: file,
        name: rec.name,
        size: rec.size,
        mtime: rec.mtime,
        active: file === idx.active,
        verified: rec.verified,
        strategy: normalizeStrategy(rec.strategy)
      });
    }
    out.sort((a, b) => b.mtime - a.mtime);
    return out;
  }

  /** Read per-profile Smart/AI routing config. Legacy records without strategy default to 'original'. */
  export function getProfileRouting(context: common.Context, file: string): ProfileRoutingConfig {
    assertValidFile(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) {
      return { strategy: 'original', aiPolicy: { mode: 'auto' }, manualOnlyProxies: [] };
    }
    return {
      strategy: normalizeStrategy(rec.strategy),
      aiPolicy: cloneAiPolicy(rec.aiPolicy),
      manualOnlyProxies: sanitizeManualOnlyList(rec.manualOnlyProxies)
    };
  }

  /** Atomically persist per-profile routing config without affecting any other profile. */
  export function updateProfileRouting(context: common.Context, file: string,
    patch: Partial<ProfileRoutingConfig>): ProfileRoutingConfig {
    assertValidFile(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) {
      throw new Error('配置文件不存在');
    }
    if (patch.strategy !== undefined) {
      if (patch.strategy !== 'auto' && patch.strategy !== 'smart' && patch.strategy !== 'original') {
        throw new Error('无效的分流策略');
      }
      rec.strategy = patch.strategy;
    }
    if (patch.aiPolicy !== undefined) {
      rec.aiPolicy = cloneAiPolicy(patch.aiPolicy);
    }
    if (patch.manualOnlyProxies !== undefined) {
      rec.manualOnlyProxies = sanitizeManualOnlyList(patch.manualOnlyProxies);
    }
    writeIndex(context, idx);
    return {
      strategy: normalizeStrategy(rec.strategy),
      aiPolicy: cloneAiPolicy(rec.aiPolicy),
      manualOnlyProxies: sanitizeManualOnlyList(rec.manualOnlyProxies)
    };
  }

  /** Lock an 'auto' profile strategy to Go's first resolved outcome; never overwrites an explicit choice. */
  export function lockResolvedStrategy(context: common.Context, file: string,
    resolved: ResolvedStrategy): boolean {
    assertValidFile(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { return false; }
    if (rec.strategy !== 'auto') { return false; }
    rec.strategy = resolved;
    writeIndex(context, idx);
    Logger.info(TAG, `strategy locked ${file} -> ${resolved}`);
    return true;
  }

  export function getMeta(context: common.Context): Record<string, ProfileMetaExt> {
    const idx = readIndex(context);
    const out: Record<string, ProfileMetaExt> = {};
    for (const file of Object.keys(idx.profiles)) {
      out[file] = idx.profiles[file].meta;
    }
    return out;
  }

  export function setMetaEntry(context: common.Context, file: string, entry: ProfileMetaExt): void {
    const idx = readIndex(context);
    if (idx.profiles[file] === undefined) { return; }
    idx.profiles[file].meta = entry;
    writeIndex(context, idx);
  }

  export function deleteMetaEntry(context: common.Context, file: string): void {
    const idx = readIndex(context);
    if (idx.profiles[file] === undefined) { return; }
    const next: Record<string, ProfileMetaExt> = {};
    // Keep record intact; meta deletion only clears origin/sub metadata.
    void next;
    idx.profiles[file].meta = localImportMeta();
    writeIndex(context, idx);
  }

  export function getActiveFile(context: common.Context): string {
    return readIndex(context).active;
  }

  export function setActive(context: common.Context, file: string): void {
    const idx = readIndex(context);
    if (file.length > 0 && idx.profiles[file] === undefined) {
      throw new Error('配置文件不存在');
    }
    idx.active = file;
    writeIndex(context, idx);
    Logger.info(TAG, `active -> ${file}`);
  }

  export function absPath(context: common.Context, file: string): string {
    return itemPath(context, file);
  }

  export function getOrigin(context: common.Context, file: string): string {
    return readIndex(context).profiles[file]?.meta.origin ?? '';
  }

  export function updateState(context: common.Context, file: string): ProfileUpdateState {
    assertValidFile(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec !== undefined) { return rec.updateState; }
    return { id: util.generateRandomUUID(true), attemptedAt: 0, succeededAt: 0, failedAt: 0, retryAt: 0 };
  }

  export function saveUpdateState(context: common.Context, file: string, state: ProfileUpdateState): void {
    assertValidFile(file);
    const idx = readIndex(context);
    if (idx.profiles[file] === undefined) { return; }
    idx.profiles[file].updateState = state;
    writeIndex(context, idx);
  }

  function sanitizeConfigContent(content: string): string {
    let text = content;
    if (text.charCodeAt(0) === 0xFEFF) { text = text.slice(1); }
    for (let i = 0; i < text.length; i++) {
      const c = text.charCodeAt(i);
      if ((c < 0x20 && c !== 0x09 && c !== 0x0A && c !== 0x0D) || c === 0x7F || (c >= 0x80 && c <= 0x9F)) {
        throw new Error(`配置含非法控制字符(0x${c.toString(16)})，请确认文件为 UTF-8 编码`);
      }
    }
    return text;
  }

  function validateConfigLight(content: string): void {
    BoundedFileReader.checkConfigSize(content);
    if (content.length < 16) {
      throw new Error('内容为空或过短');
    }
    if (!content.includes('proxies:') && !content.includes('proxy-providers:') && !content.includes('proxy-groups:')) {
      throw new Error('不是合法的 mihomo 配置（缺少 proxies/proxy-groups）');
    }
  }

  export function prepareContent(content: string): string {
    const clean = sanitizeConfigContent(content);
    validateConfigLight(clean);
    return clean;
  }

  /** 读取当前激活配置内容；若损坏尝试回退同一配置的 LKG 快照。 */
  export function getActiveContent(context: common.Context): string | null {
    const file = getActiveFile(context);
    if (file.length === 0) { return null; }
    return getProfileContent(context, file);
  }

  /** 读取指定配置当前快照（不回退）。 */
  export function getCurrentContent(context: common.Context, file: string): string | null {
    try {
      const p = itemPath(context, file);
      if (fileIo.accessSync(p)) {
        return sanitizeConfigContent(fileIo.readTextSync(p));
      }
    } catch (e) {
      Logger.warn(TAG, `read current ${file} failed: ${(e as Error).message ?? JSON.stringify(e)}`);
    }
    return null;
  }

  /** 读取同一配置的 LKG（上一份可用快照）。 */
  export function getLkgContent(context: common.Context, file: string): string | null {
    try {
      const backup = lkgPath(context, file);
      if (fileIo.accessSync(backup)) {
        return sanitizeConfigContent(fileIo.readTextSync(backup));
      }
    } catch (e) {
      Logger.error(TAG, `read LKG ${file} failed: ${(e as Error).message ?? JSON.stringify(e)}`);
    }
    return null;
  }

  export function getProfileContent(context: common.Context, file: string): string | null {
    const current = getCurrentContent(context, file);
    if (current !== null) { return current; }
    return getLkgContent(context, file);
  }

  export async function getProfileContentAsync(context: common.Context, file: string,
    current?: () => boolean): Promise<string | null> {
    const path = itemPath(context, file);
    if (!fileIo.accessSync(path)) { return null; }
    const bytes = await BoundedFileReader.bytes(path, CORE_CONFIG_BYTES, current);
    const content = await BoundedFileReader.decodeUtf8(bytes, current);
    return sanitizeConfigContent(content);
  }

  /** 标记当前快照已由 Go 内核验证生效，并将其保存为 LKG（上一份可用快照）。 */
  export function markVerified(context: common.Context, file: string): void {
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { return; }
    const current = itemPath(context, file);
    if (!fileIo.accessSync(current)) { return; }
    const content = fileIo.readTextSync(current);
    atomicText(lkgPath(context, file), content);
    rec.verified = true;
    rec.hasLkg = true;
    writeIndex(context, idx);
  }

  function replaceProfileContent(context: common.Context, file: string, content: string,
    meta: ProfileMetaExt, verified: boolean): void {
    const clean = prepareContent(content);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { throw new Error('配置文件不存在'); }
    const p = itemPath(context, file);
    // 仅当原当前快照已验证且 LKG 存在策略允许时才保留 LKG；不覆盖已验证 LKG。
    if (rec.verified && fileIo.accessSync(p)) {
      atomicText(lkgPath(context, file), fileIo.readTextSync(p));
      rec.hasLkg = true;
    }
    atomicText(p, clean);
    rec.meta = meta;
    rec.verified = verified;
    rec.size = util.TextEncoder.create('utf-8').encodeInto(clean).byteLength;
    rec.mtime = Math.floor(Date.now() / 1000);
    writeIndex(context, idx);
    Logger.info(TAG, `profile ${file} replaced (${rec.size} bytes, verified=${verified})`);
  }

  export function updateProfileContent(context: common.Context, file: string, content: string): void {
    const idx = readIndex(context);
    const prev = idx.profiles[file]?.meta ?? localImportMeta();
    replaceProfileContent(context, file, content, {
      origin: prev.origin,
      sub: prev.sub,
      updatedAt: Math.floor(Date.now() / 1000)
    }, false);
  }

  export function commitDownloaded(context: common.Context, file: string, candidate: DownloadedProfile): void {
    replaceProfileContent(context, file, candidate.content, candidate.meta, false);
  }

  export async function deleteProfile(context: common.Context, file: string): Promise<void> {
    assertValidFile(file);
    const p = itemPath(context, file);
    if (fileIo.accessSync(p)) { await fileIo.unlink(p); }
    const lkg = lkgPath(context, file);
    if (fileIo.accessSync(lkg)) {
      try { await fileIo.unlink(lkg); } catch (_) {}
    }
    const idx = readIndex(context);
    const next: Record<string, StoredProfileRecord> = {};
    for (const k of Object.keys(idx.profiles)) {
      if (k !== file) { next[k] = idx.profiles[k]; }
    }
    idx.profiles = next;
    if (idx.active === file) { idx.active = ''; }
    writeIndex(context, idx);
  }

  export function renameProfile(context: common.Context, oldFile: string, newName: string): string {
    assertValidFile(oldFile);
    let target = newName.trim().replace(/[\/\\]/g, '_');
    if (target.length === 0) { throw new Error('名称不能为空'); }
    if (!/\.(yaml|yml)$/i.test(target)) { target = `${target}.yaml`; }
    assertValidFile(target);
    if (target === oldFile) { return oldFile; }

    const idx = readIndex(context);
    const rec = idx.profiles[oldFile];
    if (rec === undefined) { throw new Error('配置文件不存在'); }
    if (idx.profiles[target] !== undefined || pendingImports.includes(target)) {
      throw new Error('目标名称已有资料，请使用其他名称');
    }
    const oldPath = itemPath(context, oldFile);
    const newPath = itemPath(context, target);
    const oldLkg = lkgPath(context, oldFile);
    const newLkg = lkgPath(context, target);
    fileIo.moveFileSync(oldPath, newPath);
    if (fileIo.accessSync(oldLkg)) {
      try { fileIo.moveFileSync(oldLkg, newLkg); } catch (_) {
        try { fileIo.moveFileSync(newPath, oldPath); } catch (_) {}
        throw new Error('重命名备份快照失败');
      }
    }
    rec.name = target.replace(/\.(yaml|yml)$/i, '');
    const next: Record<string, StoredProfileRecord> = {};
    for (const k of Object.keys(idx.profiles)) {
      if (k !== oldFile) { next[k] = idx.profiles[k]; }
    }
    next[target] = rec;
    idx.profiles = next;
    if (idx.active === oldFile) { idx.active = target; }
    writeIndex(context, idx);
    return target;
  }

  function subscriptionUserAgent(): string {
    const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    return `ClashMeta/1.0 Cexing/${info.versionName}`;
  }

  function localImportMeta(): ProfileMetaExt {
    return {
      origin: '',
      sub: { upload: 0, download: 0, total: 0, expire: 0 },
      updatedAt: Math.floor(Date.now() / 1000)
    };
  }

  function metaEntryFromResp(resp: http.HttpResponse, url: string): ProfileMetaExt {
    const fetchedAt = Math.floor(Date.now() / 1000);
    return {
      origin: url,
      sub: SubscriptionInfo.parse(resp.header as Record<string, Object>, fetchedAt),
      updatedAt: fetchedAt
    };
  }

  function checkImport(current?: () => boolean): void {
    if (current !== undefined && !current()) { throw new ImportFailure('cancelled', 'prepare'); }
  }

  function allocateFileName(context: common.Context, name: string): string {
    let file = /\.(yaml|yml)$/i.test(name) ? name : `${name}.yaml`;
    file = file.replace(/[\/\\]/g, '_');
    if (!/^[^\u0000-\u001f]{1,128}\.ya?ml$/i.test(file)) { throw new ImportFailure('format', 'prepare'); }
    const idx = readIndex(context);
    const stem = file.replace(/\.(yaml|yml)$/i, '');
    const ext = file.substring(stem.length);
    let suffix = 2;
    while (idx.profiles[file] !== undefined || pendingImports.includes(file) ||
      fileIo.accessSync(`${ensureDirs(context)}/${file}`)) {
      file = `${stem} (${suffix++})${ext}`;
    }
    if (file.length > 128) { throw new ImportFailure('format', 'prepare'); }
    return file;
  }

  function save(context: common.Context, name: string, content: string, meta: ProfileMetaExt,
    initialStrategy: ProfileStrategy = 'auto'): string {
    const file = allocateFileName(context, name);
    pendingImports.push(file);
    try {
      const target = itemPath(context, file);
      atomicText(target, content);
      const size = util.TextEncoder.create('utf-8').encodeInto(content).byteLength;
      const idx = readIndex(context);
      const id = util.generateRandomUUID(true);
      idx.profiles[file] = {
        name: file.replace(/\.(yaml|yml)$/i, ''),
        meta: meta,
        verified: false,
        hasLkg: false,
        size: size,
        mtime: Math.floor(Date.now() / 1000),
        updateState: { id: id, attemptedAt: 0, succeededAt: 0, failedAt: 0, retryAt: 0 },
        strategy: initialStrategy,
        aiPolicy: { mode: 'auto' },
        manualOnlyProxies: []
      };
      if (idx.active.length === 0) { idx.active = file; }
      writeIndex(context, idx);
      return file;
    } finally {
      pendingImports = pendingImports.filter((f: string) => f !== file);
    }
  }

  async function saveAsync(context: common.Context, name: string, content: string, meta: ProfileMetaExt,
    current?: () => boolean, initialStrategy: ProfileStrategy = 'auto'): Promise<string> {
    checkImport(current);
    const file = allocateFileName(context, name);
    pendingImports.push(file);
    const target = itemPath(context, file);
    const temp = `${target}.pending-${util.generateRandomUUID(true)}`;
    let opened: fileIo.File | null = null;
    try {
      opened = await fileIo.open(temp, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      const encoder = util.TextEncoder.create('utf-8');
      let written = 0;
      for (let start = 0; start < content.length;) {
        checkImport(current);
        let end = Math.min(start + 64 * 1024, content.length);
        if (end < content.length && content.charCodeAt(end - 1) >= 0xd800 && content.charCodeAt(end - 1) <= 0xdbff) { end--; }
        const chunk = encoder.encodeInto(content.substring(start, end));
        let offset = 0;
        while (offset < chunk.byteLength) {
          checkImport(current);
          const count = await fileIo.write(opened.fd, chunk.buffer.slice(offset), { offset: written });
          if (!Number.isInteger(count) || count <= 0 || count > chunk.byteLength - offset) {
            throw new ImportFailure('storage', 'write');
          }
          offset += count;
          written += count;
        }
        start = end;
      }
      checkImport(current);
      await fileIo.fsync(opened.fd);
      await fileIo.close(opened);
      opened = null;
      checkImport(current);
      fileIo.moveFileSync(temp, target);
      const idx = readIndex(context);
      const id = util.generateRandomUUID(true);
      idx.profiles[file] = {
        name: file.replace(/\.(yaml|yml)$/i, ''),
        meta: meta,
        verified: false,
        hasLkg: false,
        size: written,
        mtime: Math.floor(Date.now() / 1000),
        updateState: { id: id, attemptedAt: 0, succeededAt: 0, failedAt: 0, retryAt: 0 },
        strategy: initialStrategy,
        aiPolicy: { mode: 'auto' },
        manualOnlyProxies: []
      };
      if (idx.active.length === 0) { idx.active = file; }
      writeIndex(context, idx);
      return file;
    } catch (error) {
      if (opened !== null) {
        try { await fileIo.close(opened); } catch (_) {}
      }
      try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (_) {}
      throw ImportFailures.from(error as Error, 'write');
    } finally {
      pendingImports = pendingImports.filter((f: string) => f !== file);
    }
  }

  export async function importFromUrl(context: common.Context, url: string, current?: () => boolean,
    initialStrategy: ProfileStrategy = 'auto'): Promise<string> {
    let req: http.HttpRequest | null = null;
    let stage = 'request';
    try {
      checkImport(current);
      req = http.createHttp();
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        header: { 'User-Agent': subscriptionUserAgent() },
        expectDataType: http.HttpDataType.STRING,
        maxLimit: IMPORT_CONFIG_BYTES,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      checkImport(current);
      if (resp.responseCode !== 200) { throw ImportFailures.http(resp.responseCode); }
      stage = 'validate';
      const raw = typeof resp.result === 'string' ? resp.result : '';
      const content = sanitizeConfigContent(raw);
      validateConfigLight(content);
      stage = 'prepare';
      const name = suggestProfileName(resp.header as Record<string, Object>,
        profileNameFromUrl(url, '新订阅'));
      return await saveAsync(context, name, content, metaEntryFromResp(resp, url), current, initialStrategy);
    } catch (error) { throw ImportFailures.from(error as Error, stage); }
    finally {
      try { req?.destroy(); } catch (_) { Logger.warn(TAG, 'stage=request kind=network status=0'); }
    }
  }

  export function importContent(context: common.Context, name: string, content: string,
    initialStrategy: ProfileStrategy = 'auto'): string {
    let stage = 'validate';
    try {
      const clean = sanitizeConfigContent(content);
      validateConfigLight(clean);
      stage = 'prepare';
      return save(context, name, clean, localImportMeta(), initialStrategy);
    } catch (error) { throw ImportFailures.from(error as Error, stage); }
  }

  export async function importContentAsync(context: common.Context, name: string, content: string,
    current?: () => boolean, initialStrategy: ProfileStrategy = 'auto'): Promise<string> {
    let stage = 'validate';
    try {
      checkImport(current);
      const clean = sanitizeConfigContent(content);
      validateConfigLight(clean);
      stage = 'prepare';
      return await saveAsync(context, name, clean, localImportMeta(), current, initialStrategy);
    } catch (error) { throw ImportFailures.from(error as Error, stage); }
  }

  export async function downloadFromOrigin(context: common.Context, file: string): Promise<DownloadedProfile> {
    const url = getOrigin(context, file);
    if (url.length === 0) {
      throw new Error('该配置无订阅来源（本地导入）');
    }
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        header: { 'User-Agent': subscriptionUserAgent() },
        expectDataType: http.HttpDataType.STRING,
        maxLimit: IMPORT_CONFIG_BYTES,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (resp.responseCode !== 200) {
        throw new Error(`HTTP ${resp.responseCode}`);
      }
      const raw = typeof resp.result === 'string' ? resp.result : '';
      const content = sanitizeConfigContent(raw);
      validateConfigLight(content);
      return { content: content, meta: metaEntryFromResp(resp, url) };
    } finally {
      req.destroy();
    }
  }
}
