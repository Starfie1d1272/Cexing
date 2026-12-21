package main

import (
	"encoding/binary"
	"errors"
	"hash/fnv"
	"io"
	"os"
	"path/filepath"
	"syscall"

	"github.com/metacubex/mihomo/log"
)

const (
	bboltMagic           uint32 = 0xED0CDAED
	bboltVersion         uint32 = 2
	bboltPageHeaderBytes        = 16
	bboltMetaBytes              = 64
	bboltChecksumOffset         = 56
	bboltMinMetaPageSize        = 1024
)

// ensureCacheDbSafe checks home/cache.db before mihomo's cachefile package opens it.
// Mihomo's cachefile.initCache removes cache.db immediately on bbolt ErrInvalid,
// ErrChecksum, or ErrVersionMismatch. To preserve evidence without risking real data
// on lock contention, permission errors, ENOSPC, or normal upgrades, we validate the
// two bbolt meta pages directly and only rename-backup a confirmed corrupt file once.
func ensureCacheDbSafe(home string) {
	path := filepath.Join(home, "cache.db")
	st, err := os.Lstat(path)
	if err != nil {
		// Missing, permission denied, or other stat failure: leave untouched.
		return
	}
	if !st.Mode().IsRegular() {
		return
	}
	corrupt, reason := isCacheDbCorrupt(path, st.Size())
	if !corrupt {
		return
	}
	backup := path + ".corrupt.bak"
	if err := os.Rename(path, backup); err != nil {
		log.Warnln("[OHOS] cache.db backup failed (%s), keeping original: %v", reason, err)
		return
	}
	log.Warnln("[OHOS] cache.db %s; backed up to cache.db.corrupt.bak for clean rebuild", reason)
}

func isCacheDbCorrupt(path string, size int64) (bool, string) {
	if size == 0 {
		// Empty file: treat as uninitialized, let bbolt initialize normally.
		return false, ""
	}
	f, err := os.Open(path)
	if err != nil {
		// Permission errors, etc. must not trigger backup or removal.
		return false, ""
	}
	defer f.Close()

	// Check non-blocking shared flock so lock contention is never misclassified as corruption.
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_SH|syscall.LOCK_NB); err != nil {
		if errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN) {
			return false, ""
		}
		return false, ""
	}
	defer func() { _ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN) }()

	if size < bboltPageHeaderBytes+bboltMetaBytes {
		return true, "truncated header"
	}

	page0 := make([]byte, bboltPageHeaderBytes+bboltMetaBytes)
	if _, err := io.ReadFull(f, page0); err != nil {
		return false, ""
	}
	ok0, pageSize0, reason0 := validateBboltMetaPage(page0)
	if ok0 {
		return false, ""
	}

	// bbolt keeps two meta pages (0 and 1). Only treat as corrupt if both fail.
	if pageSize0 >= bboltMinMetaPageSize && pageSize0%512 == 0 && size >= int64(pageSize0)+bboltPageHeaderBytes+bboltMetaBytes {
		page1 := make([]byte, bboltPageHeaderBytes+bboltMetaBytes)
		if _, err := f.ReadAt(page1, int64(pageSize0)); err == nil {
			if ok1, _, _ := validateBboltMetaPage(page1); ok1 {
				return false, ""
			}
		}
	}
	return true, reason0
}

func validateBboltMetaPage(buf []byte) (ok bool, pageSize uint32, reason string) {
	if len(buf) < bboltPageHeaderBytes+bboltMetaBytes {
		return false, 0, "short meta page"
	}
	meta := buf[bboltPageHeaderBytes : bboltPageHeaderBytes+bboltMetaBytes]
	magic := binary.LittleEndian.Uint32(meta[0:4])
	version := binary.LittleEndian.Uint32(meta[4:8])
	pageSize = binary.LittleEndian.Uint32(meta[8:12])
	storedChecksum := binary.LittleEndian.Uint64(meta[bboltChecksumOffset:bboltMetaBytes])

	if magic != bboltMagic {
		return false, pageSize, "invalid magic"
	}
	if version != bboltVersion {
		return false, pageSize, "incompatible version"
	}
	h := fnv.New64a()
	_, _ = h.Write(meta[:bboltChecksumOffset])
	if h.Sum64() != storedChecksum {
		return false, pageSize, "checksum mismatch"
	}
	return true, pageSize, ""
}
