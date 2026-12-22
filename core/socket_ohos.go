//go:build ohos

package main

/*
#cgo LDFLAGS: -lnet_connection
#include <network/netmanager/net_connection.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <unistd.h>

// Cache the default physical network handle and invalidate via Network Kit callbacks
// to avoid querying Binder on every outbound dial.
static pthread_mutex_t cexing_net_mu = PTHREAD_MUTEX_INITIALIZER;
static int cexing_watch_attempted = 0;
static atomic_int cexing_net_watched = 0;
static atomic_int cexing_notify_fd = -1;
static atomic_int_fast32_t cexing_last_net_id = 0;
static atomic_uint_fast32_t cexing_net_events = 0;
// High 32 bits: network generation; low 32 bits: positive netId; 0 means empty cache.
static atomic_uint_fast32_t cexing_net_gen = 1;
static atomic_uint_fast64_t cexing_cached_entry = 0;

#define CEXING_EVT_DNS   1u
#define CEXING_EVT_RESET 2u

static void cexing_set_notify_fd(int fd) {
	atomic_store_explicit(&cexing_notify_fd, fd, memory_order_release);
}

static uint32_t cexing_take_net_events(void) {
	return atomic_exchange_explicit(&cexing_net_events, 0, memory_order_acq_rel);
}

static void cexing_invalidate_cache_only(void) {
	atomic_fetch_add_explicit(&cexing_net_gen, 1, memory_order_acq_rel);
	atomic_store_explicit(&cexing_cached_entry, 0, memory_order_release);
}

static void cexing_signal_net_event(uint32_t evt) {
	// Only touch lock-free atomics and async-signal-safe non-blocking pipe write inside callbacks.
	atomic_fetch_or_explicit(&cexing_net_events, evt, memory_order_acq_rel);
	int fd = atomic_load_explicit(&cexing_notify_fd, memory_order_acquire);
	if (fd >= 0) {
		uint8_t b = 1;
		ssize_t ignored = write(fd, &b, 1);
		(void)ignored;
	}
}

static void cexing_socket_net_available(NetConn_NetHandle *handle) {
	cexing_invalidate_cache_only();
	int32_t net_id = (handle != NULL) ? handle->netId : 0;
	if (net_id <= 0) {
		return;
	}
	int32_t prev = atomic_exchange_explicit(&cexing_last_net_id, net_id, memory_order_acq_rel);
	// Initial callback registration (prev == 0) fires onNetworkAvailable for the already-active
	// network. Reset on netId switch (prev > 0 && prev != net_id) or recovery after netLost (prev < 0).
	if (prev < 0 || (prev > 0 && prev != net_id)) {
		cexing_signal_net_event(CEXING_EVT_RESET);
	}
}

static void cexing_socket_net_properties(NetConn_NetHandle *handle, NetConn_ConnectionProperties *properties) {
	(void) properties;
	cexing_invalidate_cache_only();
	int32_t net_id = (handle != NULL) ? handle->netId : 0;
	int32_t prev = atomic_load_explicit(&cexing_last_net_id, memory_order_acquire);
	if (prev == 0) {
		if (net_id > 0) {
			atomic_store_explicit(&cexing_last_net_id, net_id, memory_order_release);
		}
		return;
	}
	if (prev < 0) {
		if (net_id > 0) {
			atomic_store_explicit(&cexing_last_net_id, net_id, memory_order_release);
			cexing_signal_net_event(CEXING_EVT_RESET);
		}
		return;
	}
	if (net_id > 0 && net_id != prev) {
		atomic_store_explicit(&cexing_last_net_id, net_id, memory_order_release);
		cexing_signal_net_event(CEXING_EVT_RESET);
		return;
	}
	// Same netId (e.g. IPv6 RA / DHCP / DNS property update): refresh DNS without killing active connections.
	cexing_signal_net_event(CEXING_EVT_DNS);
}

static void cexing_socket_net_capabilities(NetConn_NetHandle *handle, NetConn_NetCapabilities *capabilities) {
	(void) handle;
	(void) capabilities;
}

static void cexing_socket_net_lost(NetConn_NetHandle *handle) {
	(void) handle;
	cexing_invalidate_cache_only();
	int32_t prev = atomic_load_explicit(&cexing_last_net_id, memory_order_acquire);
	if (prev > 0) {
		atomic_store_explicit(&cexing_last_net_id, -1, memory_order_release);
		cexing_signal_net_event(CEXING_EVT_RESET);
	}
}

static void cexing_socket_net_unavailable(void) {
	cexing_invalidate_cache_only();
	int32_t prev = atomic_load_explicit(&cexing_last_net_id, memory_order_acquire);
	if (prev > 0) {
		atomic_store_explicit(&cexing_last_net_id, -1, memory_order_release);
		cexing_signal_net_event(CEXING_EVT_RESET);
	}
}

static void cexing_socket_net_block(NetConn_NetHandle *handle, bool blocked) {
	(void) handle;
	(void) blocked;
}

static int cexing_try_read_cached(NetConn_NetHandle *out) {
	if (atomic_load_explicit(&cexing_net_watched, memory_order_acquire) == 0) {
		return 0;
	}
	uint32_t gen = atomic_load_explicit(&cexing_net_gen, memory_order_acquire);
	uint64_t entry = atomic_load_explicit(&cexing_cached_entry, memory_order_acquire);
	if (entry == 0 || (uint32_t)(entry >> 32) != gen) {
		return 0;
	}
	int32_t net_id = (int32_t)(entry & 0xFFFFFFFFu);
	if (net_id <= 0) {
		return 0;
	}
	out->netId = net_id;
	return 1;
}

static int32_t cexing_resolve_default_net(NetConn_NetHandle *out, int force_refresh, int *from_cache) {
	*from_cache = 0;
	if (!force_refresh && cexing_try_read_cached(out)) {
		*from_cache = 1;
		return 0;
	}
	pthread_mutex_lock(&cexing_net_mu);
	if (!cexing_watch_attempted) {
		static NetConn_NetConnCallback callbacks = {
			.onNetworkAvailable = cexing_socket_net_available,
			.onNetCapabilitiesChange = cexing_socket_net_capabilities,
			.onConnetionProperties = cexing_socket_net_properties,
			.onNetLost = cexing_socket_net_lost,
			.onNetUnavailable = cexing_socket_net_unavailable,
			.onNetBlockStatusChange = cexing_socket_net_block,
		};
		uint32_t callbackId = 0;
		cexing_watch_attempted = 1;
		if (OH_NetConn_RegisterDefaultNetConnCallback(&callbacks, &callbackId) == 0) {
			atomic_store_explicit(&cexing_net_watched, 1, memory_order_release);
		}
	}
	if (force_refresh) {
		atomic_store_explicit(&cexing_cached_entry, 0, memory_order_release);
	} else if (cexing_try_read_cached(out)) {
		pthread_mutex_unlock(&cexing_net_mu);
		*from_cache = 1;
		return 0;
	}
	int watched = atomic_load_explicit(&cexing_net_watched, memory_order_acquire);
	uint32_t gen_before = atomic_load_explicit(&cexing_net_gen, memory_order_acquire);
	NetConn_NetHandle handle = {0};
	int32_t result = OH_NetConn_GetDefaultNet(&handle);
	if (result == 0 && watched != 0 && handle.netId > 0) {
		uint32_t gen_after = atomic_load_explicit(&cexing_net_gen, memory_order_acquire);
		if (gen_before == gen_after) {
			uint64_t packed = ((uint64_t)gen_before << 32) | (uint32_t)handle.netId;
			atomic_store_explicit(&cexing_cached_entry, packed, memory_order_release);
		}
	}
	pthread_mutex_unlock(&cexing_net_mu);
	if (result != 0) {
		return result;
	}
	*out = handle;
	return 0;
}

static int32_t cexing_bind_socket(int32_t fd) {
	NetConn_NetHandle handle = {0};
	int from_cache = 0;
	int32_t result = cexing_resolve_default_net(&handle, 0, &from_cache);
	if (result != 0) {
		return result;
	}
	result = OH_NetConn_BindSocket(fd, &handle);
	if (result != 0 && from_cache) {
		// Force-refresh and retry only once when a cached handle fails; fail-closed otherwise.
		result = cexing_resolve_default_net(&handle, 1, &from_cache);
		if (result != 0) {
			return result;
		}
		result = OH_NetConn_BindSocket(fd, &handle);
	}
	return result;
}
*/
import "C"

import (
	"fmt"
	"os"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

// Limit concurrent cgo calls so bursts of dials do not spawn excessive OS threads.
var (
	protectSlots   = make(chan struct{}, 8)
	netWatcherOnce sync.Once
)

func init() {
	// Go bypasses libc process protection; bind each outbound socket to the
	// physical default network before connect/send so traffic does not loop into TUN.
	dialer.DefaultSocketHook = protectSocket
	startPhysicalNetChangeWatcher()
}

func startPhysicalNetChangeWatcher() {
	netWatcherOnce.Do(func() {
		var fds [2]int
		if err := syscall.Pipe2(fds[:], syscall.O_NONBLOCK|syscall.O_CLOEXEC); err != nil {
			return
		}
		// Keep write fd open for process lifetime so unsynchronized C Network Kit callbacks
		// never write into a closed/reused fd.
		r := os.NewFile(uintptr(fds[0]), "cexing-net-notify-r")
		C.cexing_set_notify_fd(C.int(fds[1]))
		go func() {
			defer r.Close()
			buf := make([]byte, 64)
			for {
				n, err := r.Read(buf)
				if err != nil || n == 0 {
					return
				}
				// Debounce bursts of Network Kit callbacks during Wi-Fi <-> cellular handoff.
				time.Sleep(350 * time.Millisecond)
				drainNonBlocking(r, buf)
				events := uint32(C.cexing_take_net_events())
				if events != 0 {
					flushOnPhysicalNetChange(events&C.CEXING_EVT_RESET != 0)
				}
			}
		}()
	})
}

func drainNonBlocking(r *os.File, buf []byte) {
	rc, err := r.SyscallConn()
	if err != nil {
		return
	}
	_ = rc.Read(func(fd uintptr) bool {
		for {
			_, rerr := syscall.Read(int(fd), buf)
			if rerr == syscall.EINTR {
				continue
			}
			if rerr != nil {
				break
			}
		}
		return true
	})
}

func flushOnPhysicalNetChange(closeConnections bool) {
	runLock.Lock()
	active := tunListener != nil
	runLock.Unlock()
	if !active {
		return
	}
	resolver.ResetConnection()
	resolver.ClearCache()
	if !closeConnections {
		log.Infoln("[OHOS] physical network properties changed: flushed DNS cache")
		return
	}
	closed := 0
	statistic.DefaultManager.Range(func(c statistic.Tracker) bool {
		_ = c.Close()
		closed++
		return true
	})
	log.Infoln("[OHOS] physical network changed: flushed DNS cache and closed %d stale connections", closed)
}

func protectSocket(_, _ string, raw syscall.RawConn) error {
	protectSlots <- struct{}{}
	defer func() { <-protectSlots }()
	var result C.int32_t
	if err := raw.Control(func(fd uintptr) {
		result = C.cexing_bind_socket(C.int32_t(fd))
	}); err != nil {
		return err
	}
	if result != 0 {
		return fmt.Errorf("protect outbound socket: %d", int32(result))
	}
	return nil
}
