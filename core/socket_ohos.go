//go:build ohos

package main

/*
#cgo LDFLAGS: -lnet_connection
#include <network/netmanager/net_connection.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

// Cache the default physical network handle and invalidate via Network Kit callbacks
// to avoid querying Binder on every outbound dial.
static pthread_mutex_t cexing_net_mu = PTHREAD_MUTEX_INITIALIZER;
static int cexing_watch_attempted = 0;
static atomic_int cexing_net_watched = 0;
// High 32 bits: network generation; low 32 bits: positive netId; 0 means empty cache.
static atomic_uint_fast32_t cexing_net_gen = 1;
static atomic_uint_fast64_t cexing_cached_entry = 0;

static void cexing_socket_net_invalidate(void) {
	// Only touch lock-free atomics inside Network Kit callbacks to prevent reentrancy deadlocks.
	atomic_fetch_add_explicit(&cexing_net_gen, 1, memory_order_acq_rel);
	atomic_store_explicit(&cexing_cached_entry, 0, memory_order_release);
}

static void cexing_socket_net_available(NetConn_NetHandle *handle) {
	(void) handle;
	cexing_socket_net_invalidate();
}

static void cexing_socket_net_properties(NetConn_NetHandle *handle, NetConn_ConnectionProperties *properties) {
	(void) handle;
	(void) properties;
	cexing_socket_net_invalidate();
}

static void cexing_socket_net_capabilities(NetConn_NetHandle *handle, NetConn_NetCapabilities *capabilities) {
	(void) handle;
	(void) capabilities;
}

static void cexing_socket_net_lost(NetConn_NetHandle *handle) {
	(void) handle;
	cexing_socket_net_invalidate();
}

static void cexing_socket_net_unavailable(void) {
	cexing_socket_net_invalidate();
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
	"syscall"

	"github.com/metacubex/mihomo/component/dialer"
)

// Limit concurrent cgo calls so bursts of dials do not spawn excessive OS threads.
var protectSlots = make(chan struct{}, 8)

func init() {
	// Go bypasses libc process protection; bind each outbound socket to the
	// physical default network before connect/send so traffic does not loop into TUN.
	dialer.DefaultSocketHook = protectSocket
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
