package main

import (
	"encoding/binary"
	"hash/fnv"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func makeMetaPage(magic, version, pageSize uint32, corruptChecksum bool) []byte {
	buf := make([]byte, bboltPageHeaderBytes+bboltMetaBytes)
	meta := buf[bboltPageHeaderBytes : bboltPageHeaderBytes+bboltMetaBytes]
	binary.LittleEndian.PutUint32(meta[0:4], magic)
	binary.LittleEndian.PutUint32(meta[4:8], version)
	binary.LittleEndian.PutUint32(meta[8:12], pageSize)
	h := fnv.New64a()
	_, _ = h.Write(meta[:bboltChecksumOffset])
	sum := h.Sum64()
	if corruptChecksum {
		sum ^= 1
	}
	binary.LittleEndian.PutUint64(meta[bboltChecksumOffset:bboltMetaBytes], sum)
	return buf
}

func TestCacheDbGuard(t *testing.T) {
	t.Run("missing file is no-op", func(t *testing.T) {
		dir := t.TempDir()
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(filepath.Join(dir, "cache.db.corrupt.bak")); !os.IsNotExist(err) {
			t.Fatal("unexpected backup for missing file")
		}
	})

	t.Run("valid meta page preserved", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		page := makeMetaPage(bboltMagic, bboltVersion, 4096, false)
		if err := os.WriteFile(p, page, 0o600); err != nil {
			t.Fatal(err)
		}
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p); err != nil {
			t.Fatalf("valid cache.db removed: %v", err)
		}
		if _, err := os.Stat(p + ".corrupt.bak"); !os.IsNotExist(err) {
			t.Fatal("valid cache.db should not be backed up")
		}
	})

	t.Run("corrupt magic backed up once", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		page := makeMetaPage(0xDEADBEEF, bboltVersion, 4096, false)
		if err := os.WriteFile(p, page, 0o600); err != nil {
			t.Fatal(err)
		}
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p); !os.IsNotExist(err) {
			t.Fatal("corrupt cache.db should have been moved aside")
		}
		if _, err := os.Stat(p + ".corrupt.bak"); err != nil {
			t.Fatalf("expected backup file: %v", err)
		}
	})

	t.Run("checksum mismatch backed up", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		page := makeMetaPage(bboltMagic, bboltVersion, 4096, true)
		if err := os.WriteFile(p, page, 0o600); err != nil {
			t.Fatal(err)
		}
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p + ".corrupt.bak"); err != nil {
			t.Fatalf("expected backup on checksum mismatch: %v", err)
		}
	})

	t.Run("version mismatch backed up", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		page := makeMetaPage(bboltMagic, 99, 4096, false)
		if err := os.WriteFile(p, page, 0o600); err != nil {
			t.Fatal(err)
		}
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p + ".corrupt.bak"); err != nil {
			t.Fatalf("expected backup on version mismatch: %v", err)
		}
	})

	t.Run("valid second meta page preserved", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		data := make([]byte, 4096+bboltPageHeaderBytes+bboltMetaBytes)
		copy(data[0:], makeMetaPage(bboltMagic, bboltVersion, 4096, true))
		copy(data[4096:], makeMetaPage(bboltMagic, bboltVersion, 4096, false))
		if err := os.WriteFile(p, data, 0o600); err != nil {
			t.Fatal(err)
		}
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p); err != nil {
			t.Fatal("cache.db with valid backup meta page should be preserved")
		}
	})

	t.Run("locked file preserved", func(t *testing.T) {
		dir := t.TempDir()
		p := filepath.Join(dir, "cache.db")
		page := makeMetaPage(0xDEADBEEF, bboltVersion, 4096, false)
		if err := os.WriteFile(p, page, 0o600); err != nil {
			t.Fatal(err)
		}
		f, err := os.OpenFile(p, os.O_RDWR, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
			t.Skipf("flock unavailable: %v", err)
		}
		defer func() { _ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN) }()
		ensureCacheDbSafe(dir)
		if _, err := os.Stat(p); err != nil {
			t.Fatal("locked cache.db must not be moved aside")
		}
	})
}
