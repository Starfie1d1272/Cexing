/*
 * ProfileStore.ets - 最小配置存储（profiles-v2 独立快照索引）
 * 使用独立目录 filesDir/profiles-v2/ 与全新 index-v3.json 结构，不读取、不迁移、
 * 也不删除旧版 filesDir/profiles/、filesDir/profile-versions/ 或旧 index.json 沙箱数据。
 * 每个配置维护不可变快照引用（当前快照与 LKG），YAML 写入 snapshots/<UUID>.yaml；
 * 索引原子替换是唯一发布点，成功后清理已退出引用的快照，失败时回收候选。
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
const SNAPSHOTS_DIR = 'snapshots';
const INDEX_FILE = 'index-v3.json';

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
  aiPolicy: AiPolicy;
}

export interface ProfileMeta {
  file: string;
  name: string;
  size: number;
  mtime: number;
  active: boolean;
  verified?: boolean;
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

export interface ProfileSnapshotRefs {
  currentId: string;
  lkgId: string;
}

interface SnapshotWriteResult {
  id: string;
  bytes: number;
}

interface StoredProfileRecord {
  name: string;
  meta: ProfileMetaExt;
  currentSnapshot: string;
  lkgSnapshot: string;
  verifiedSnapshot: string;
  size: number;
  mtime: number;
  updateState: ProfileUpdateState;
  aiPolicy?: AiPolicy;
}

interface StoreIndex {
  schema: number;
  active: string;
  profiles: Record<string, StoredProfileRecord>;
}

export namespace ProfileStore {
  function rootDir(context: common.Context): string {
    return `${context.filesDir}/${STORE_DIR}`;
  }

  function snapshotsDir(context: common.Context): string {
    return `${rootDir(context)}/${SNAPSHOTS_DIR}`;
  }

  function ensureDirs(context: common.Context): string {
    const d = snapshotsDir(context);
    if (!fileIo.accessSync(d)) {
      fileIo.mkdirSync(d, true);
    }
    return d;
  }

  function indexPath(context: common.Context): string {
    return `${rootDir(context)}/${INDEX_FILE}`;
  }

  function assertValidId(id: string): void {
    if (!/^[A-Za-z0-9-]{1,64}$/.test(id)) {
      throw new Error('无效的配置标识');
    }
  }

  function snapshotPath(context: common.Context, snapshotId: string): string {
    assertValidId(snapshotId);
    return `${ensureDirs(context)}/${snapshotId}.yaml`;
  }

  function emptyIndex(): StoreIndex {
    return { schema: 3, active: '', profiles: {} };
  }

  function readIndex(context: common.Context): StoreIndex {
    ensureDirs(context);
    const p = indexPath(context);
    if (!fileIo.accessSync(p)) { return emptyIndex(); }
    try {
      const raw = fileIo.readTextSync(p);
      if (raw.trim().length === 0) { return emptyIndex(); }
      const parsed = JSON.parse(raw) as StoreIndex;
      if (parsed.schema !== 3 || typeof parsed.active !== 'string' ||
        parsed.profiles === null || typeof parsed.profiles !== 'object') {
        Logger.warn(TAG, 'invalid v3 index schema, treating as empty');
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

  /** 写入新的不可变快照；失败时回收临时文件。 */
  function writeSnapshot(context: common.Context, content: string): string {
    const snapshotId = util.generateRandomUUID(true);
    const target = snapshotPath(context, snapshotId);
    const temp = `${target}.pending`;
    try {
      const data = util.TextEncoder.create('utf-8').encodeInto(content);
      const f = fileIo.openSync(temp, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        writeBytesSync(f.fd, data);
        fileIo.fsyncSync(f.fd);
      } finally {
        closeFileSync(f);
      }
      fileIo.moveFileSync(temp, target);
      return snapshotId;
    } catch (e) {
      try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (_) {}
      try { if (fileIo.accessSync(target)) { fileIo.unlinkSync(target); } } catch (_) {}
      throw (e as Error);
    }
  }

  function collectReferenced(idx: StoreIndex): Record<string, boolean> {
    const refs: Record<string, boolean> = {};
    for (const id of Object.keys(idx.profiles)) {
      const rec = idx.profiles[id];
      if (rec.currentSnapshot.length > 0) { refs[rec.currentSnapshot] = true; }
      if (rec.lkgSnapshot.length > 0) { refs[rec.lkgSnapshot] = true; }
      if (rec.verifiedSnapshot.length > 0) { refs[rec.verifiedSnapshot] = true; }
    }
    return refs;
  }

  /** 索引发布成功后清理已退出引用的旧快照。 */
  function cleanupUnreferenced(context: common.Context, idx: StoreIndex, candidates: string[]): void {
    const refs = collectReferenced(idx);
    for (const snapshotId of candidates) {
      if (snapshotId.length === 0 || refs[snapshotId] === true) { continue; }
      try {
        const p = snapshotPath(context, snapshotId);
        if (fileIo.accessSync(p)) { fileIo.unlinkSync(p); }
      } catch (_) {}
    }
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
        verified: rec.verifiedSnapshot === rec.currentSnapshot
      });
    }
    out.sort((a, b) => b.mtime - a.mtime);
    return out;
  }

  /** Read per-profile Smart AI routing config. Legacy strategy/manual fields are ignored. */
  export function getProfileRouting(context: common.Context, file: string): ProfileRoutingConfig {
    assertValidId(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) {
      return { aiPolicy: { mode: 'auto' } };
    }
    return { aiPolicy: cloneAiPolicy(rec.aiPolicy) };
  }

  /** Atomically persist per-profile routing config without affecting any other profile. */
  export function updateProfileRouting(context: common.Context, file: string,
    patch: Partial<ProfileRoutingConfig>): ProfileRoutingConfig {
    assertValidId(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) {
      throw new Error('配置文件不存在');
    }
    if (patch.aiPolicy !== undefined) {
      rec.aiPolicy = cloneAiPolicy(patch.aiPolicy);
    }
    writeIndex(context, idx);
    return { aiPolicy: cloneAiPolicy(rec.aiPolicy) };
  }

  export function getMeta(context: common.Context): Record<string, ProfileMetaExt> {
    const idx = readIndex(context);
    const out: Record<string, ProfileMetaExt> = {};
    for (const file of Object.keys(idx.profiles)) {
      out[file] = idx.profiles[file].meta;
    }
    return out;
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

  export function getOrigin(context: common.Context, file: string): string {
    return readIndex(context).profiles[file]?.meta.origin ?? '';
  }

  export function updateState(context: common.Context, file: string): ProfileUpdateState {
    assertValidId(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec !== undefined) { return rec.updateState; }
    return { id: util.generateRandomUUID(true), attemptedAt: 0, succeededAt: 0, failedAt: 0, retryAt: 0 };
  }

  export function saveUpdateState(context: common.Context, file: string, state: ProfileUpdateState): void {
    assertValidId(file);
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

  /** 捕获配置当前与 LKG 快照引用；供宿主启动时随 WANT 传递。 */
  export function getSnapshotRefs(context: common.Context, file: string): ProfileSnapshotRefs {
    assertValidId(file);
    const rec = readIndex(context).profiles[file];
    if (rec === undefined) { return { currentId: '', lkgId: '' }; }
    return { currentId: rec.currentSnapshot ?? '', lkgId: rec.lkgSnapshot ?? '' };
  }

  /** 按快照 ID 读取内容（扩展只读引用，不接触索引）。 */
  export function getSnapshotContent(context: common.Context, snapshotId: string): string | null {
    try {
      if (snapshotId.length === 0) { return null; }
      const p = snapshotPath(context, snapshotId);
      if (fileIo.accessSync(p)) {
        return sanitizeConfigContent(fileIo.readTextSync(p));
      }
    } catch (e) {
      Logger.warn(TAG, `read snapshot ${snapshotId} failed: ${(e as Error).message ?? JSON.stringify(e)}`);
    }
    return null;
  }

  /** 读取指定配置当前快照（不回退）。 */
  export function getCurrentContent(context: common.Context, file: string): string | null {
    const refs = getSnapshotRefs(context, file);
    return getSnapshotContent(context, refs.currentId);
  }

  /** 读取同一配置的 LKG（上一份已验证快照）。 */
  export function getLkgContent(context: common.Context, file: string): string | null {
    const refs = getSnapshotRefs(context, file);
    return getSnapshotContent(context, refs.lkgId);
  }

  export function getProfileContent(context: common.Context, file: string): string | null {
    const current = getCurrentContent(context, file);
    if (current !== null) { return current; }
    return getLkgContent(context, file);
  }

  export async function getProfileContentAsync(context: common.Context, file: string,
    current?: () => boolean): Promise<string | null> {
    const refs = getSnapshotRefs(context, file);
    if (refs.currentId.length === 0) { return null; }
    const path = snapshotPath(context, refs.currentId);
    if (!fileIo.accessSync(path)) { return null; }
    const bytes = await BoundedFileReader.bytes(path, CORE_CONFIG_BYTES, current);
    const content = await BoundedFileReader.decodeUtf8(bytes, current);
    return sanitizeConfigContent(content);
  }

  /** 按已验证的快照 ID 提交启动/热加载验证结果。 */
  export function markVerifiedContent(context: common.Context, file: string, snapshotId: string): boolean {
    assertValidId(file);
    assertValidId(snapshotId);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { return false; }
    if (snapshotId !== rec.currentSnapshot && snapshotId !== rec.lkgSnapshot) { return false; }
    if (!fileIo.accessSync(snapshotPath(context, snapshotId))) { return false; }
    rec.verifiedSnapshot = snapshotId;
    if (rec.lkgSnapshot.length === 0) { rec.lkgSnapshot = snapshotId; }
    writeIndex(context, idx);
    return true;
  }

  /** 仅当当前快照仍为 expectedCurrent 时提交已验证候选。 */
  export function commitVerifiedCandidate(context: common.Context, file: string, candidate: DownloadedProfile,
    expectedCurrent: string): boolean {
    assertValidId(file);
    const clean = prepareContent(candidate.content);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { return false; }
    if (expectedCurrent.length === 0 || rec.currentSnapshot !== expectedCurrent) { return false; }
    const nextSnapshotId = writeSnapshot(context, clean);
    const oldRefs = [rec.currentSnapshot, rec.lkgSnapshot, rec.verifiedSnapshot];
    const previousVerified = rec.verifiedSnapshot !== '' &&
      (rec.verifiedSnapshot === rec.currentSnapshot || rec.verifiedSnapshot === rec.lkgSnapshot)
      ? rec.verifiedSnapshot : '';
    rec.currentSnapshot = nextSnapshotId;
    rec.lkgSnapshot = previousVerified !== '' ? previousVerified : nextSnapshotId;
    rec.verifiedSnapshot = nextSnapshotId;
    rec.meta = candidate.meta;
    rec.size = util.TextEncoder.create('utf-8').encodeInto(clean).byteLength;
    rec.mtime = Math.floor(Date.now() / 1000);
    try {
      writeIndex(context, idx);
    } catch (e) {
      try { if (fileIo.accessSync(snapshotPath(context, nextSnapshotId))) { fileIo.unlinkSync(snapshotPath(context, nextSnapshotId)); } } catch (_) {}
      throw (e as Error);
    }
    cleanupUnreferenced(context, idx, oldRefs);
    Logger.info(TAG, `profile ${file} verified candidate committed (${rec.size} bytes)`);
    return true;
  }

  /** 离线或非激活更新：当前快照未验证，保留原 LKG。 */
  export function commitDownloaded(context: common.Context, file: string, candidate: DownloadedProfile): void {
    assertValidId(file);
    const clean = prepareContent(candidate.content);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { throw new Error('配置文件不存在'); }
    const nextSnapshotId = writeSnapshot(context, clean);
    const oldRefs = [rec.currentSnapshot, rec.lkgSnapshot, rec.verifiedSnapshot];
    rec.currentSnapshot = nextSnapshotId;
    rec.verifiedSnapshot = '';
    rec.meta = candidate.meta;
    rec.size = util.TextEncoder.create('utf-8').encodeInto(clean).byteLength;
    rec.mtime = Math.floor(Date.now() / 1000);
    try {
      writeIndex(context, idx);
    } catch (e) {
      try { if (fileIo.accessSync(snapshotPath(context, nextSnapshotId))) { fileIo.unlinkSync(snapshotPath(context, nextSnapshotId)); } } catch (_) {}
      throw (e as Error);
    }
    cleanupUnreferenced(context, idx, oldRefs);
    Logger.info(TAG, `profile ${file} offline snapshot replaced (${rec.size} bytes)`);
  }

  export async function deleteProfile(context: common.Context, file: string): Promise<void> {
    assertValidId(file);
    const idx = readIndex(context);
    const rec = idx.profiles[file];
    if (rec === undefined) { return; }
    const oldRefs = [rec.currentSnapshot, rec.lkgSnapshot, rec.verifiedSnapshot];
    const next: Record<string, StoredProfileRecord> = {};
    for (const k of Object.keys(idx.profiles)) {
      if (k !== file) { next[k] = idx.profiles[k]; }
    }
    idx.profiles = next;
    if (idx.active === file) { idx.active = ''; }
    writeIndex(context, idx);
    cleanupUnreferenced(context, idx, oldRefs);
  }

  /** 重命名只更新显示名，文件 ID 保持稳定。 */
  export function renameProfile(context: common.Context, oldFile: string, newName: string): string {
    assertValidId(oldFile);
    const target = newName.trim().replace(/\.(yaml|yml)$/i, '');
    if (target.length === 0) { throw new Error('名称不能为空'); }
    const idx = readIndex(context);
    const rec = idx.profiles[oldFile];
    if (rec === undefined) { throw new Error('配置文件不存在'); }
    rec.name = target;
    writeIndex(context, idx);
    return oldFile;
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

  function displayName(name: string): string {
    const clean = name.trim().replace(/\.(yaml|yml)$/i, '');
    return clean.length > 0 ? clean : '新订阅';
  }

  async function writeCandidateSnapshot(context: common.Context, content: string,
    current?: () => boolean): Promise<SnapshotWriteResult> {
    const snapshotId = util.generateRandomUUID(true);
    const target = snapshotPath(context, snapshotId);
    const temp = `${target}.pending`;
    let opened: fileIo.File | null = null;
    let written = 0;
    try {
      opened = await fileIo.open(temp, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      const encoder = util.TextEncoder.create('utf-8');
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
      return { id: snapshotId, bytes: written };
    } catch (e) {
      if (opened !== null) {
        try { await fileIo.close(opened); } catch (_) {}
      }
      try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (_) {}
      try { if (fileIo.accessSync(target)) { fileIo.unlinkSync(target); } } catch (_) {}
      throw (e as Error);
    }
  }

  async function saveAsync(context: common.Context, name: string, content: string, meta: ProfileMetaExt,
    current?: () => boolean): Promise<string> {
    checkImport(current);
    const candidate = await writeCandidateSnapshot(context, content, current);
    try {
      const idx = readIndex(context);
      const profileId = util.generateRandomUUID(true);
      const updateId = util.generateRandomUUID(true);
      idx.profiles[profileId] = {
        name: displayName(name),
        meta: meta,
        currentSnapshot: candidate.id,
        lkgSnapshot: '',
        verifiedSnapshot: '',
        size: candidate.bytes,
        mtime: Math.floor(Date.now() / 1000),
        updateState: { id: updateId, attemptedAt: 0, succeededAt: 0, failedAt: 0, retryAt: 0 },
        aiPolicy: { mode: 'auto' }
      };
      if (idx.active.length === 0) { idx.active = profileId; }
      writeIndex(context, idx);
      return profileId;
    } catch (e) {
      try {
        const p = snapshotPath(context, candidate.id);
        if (fileIo.accessSync(p)) { fileIo.unlinkSync(p); }
      } catch (_) {}
      throw ImportFailures.from(e as Error, 'write');
    }
  }

  export async function importFromUrl(context: common.Context, url: string, current?: () => boolean): Promise<string> {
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
      return await saveAsync(context, name, content, metaEntryFromResp(resp, url), current);
    } catch (error) { throw ImportFailures.from(error as Error, stage); }
    finally {
      try { req?.destroy(); } catch (_) { Logger.warn(TAG, 'stage=request kind=network status=0'); }
    }
  }

  export async function importContentAsync(context: common.Context, name: string, content: string,
    current?: () => boolean): Promise<string> {
    let stage = 'validate';
    try {
      checkImport(current);
      const clean = sanitizeConfigContent(content);
      validateConfigLight(clean);
      stage = 'prepare';
      return await saveAsync(context, name, clean, localImportMeta(), current);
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
