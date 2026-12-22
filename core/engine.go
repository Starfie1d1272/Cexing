// engine.go - mihomo 内核生命周期管理（初始化 / 启动 TUN / 停止）
//
// 启动流程:
//  1. coreInit: 设置 homeDir、日志落盘、Controller 凭据及日志级别
//  2. coreStartTun: 将订阅快照交给 renderSmartConfig 生成托管配置，再经平台投影
//     与 config.ParseRawConfig 解析 -> 启动受认证 Controller 与 executor
//     （mixed-port / DNS / external-controller）-> 用系统下发的 tun fd 起 gVisor TUN 入站
//  3. coreStop: 关 TUN、关闭监听与 Controller；Go runtime 常驻不卸载，dlclose 不安全
package main

import (
	"errors"
	"fmt"
	"net/netip"
	"os"
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/constant"
	MDNS "github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"gopkg.in/yaml.v3"
)

const (
	defaultMixedPort  = 7890
	defaultController = "127.0.0.1:9090"
	defaultDNSListen  = "127.0.0.1:1053"
)

var (
	runLock     sync.Mutex
	initialized bool
	tunListener *sing_tun.Listener
	homeDir     string
	logSub      <-chan log.Event
)

// tunExt - 宿主固定的 TUN 参数（地址、MTU、DNS 劫持不由订阅或 configJson 决定）
type tunExt struct {
	address   string
	mtu       uint32
	dnsHijack []string
}

func defaultTunExt() tunExt {
	return tunExt{
		address:   "172.19.0.1/30",
		mtu:       1400,
		dnsHijack: []string{"any:53", "tcp://any:53"},
	}
}

// Snapshot is immutable until the system TUN stops; diagnostic readers only observe it.
var tunIPv6Snapshot atomic.Pointer[bool]

func defaultTunOptions(fd int, ipv6 bool) LC.Tun {
	ext := defaultTunExt()
	opts := LC.Tun{
		Enable: true, Device: "Cexing", Stack: enforceStack(constant.TunGvisor),
		DNSHijack: ext.dnsHijack, AutoRoute: false, AutoDetectInterface: false,
		Inet4Address: []netip.Prefix{netip.MustParsePrefix(ext.address)}, MTU: ext.mtu, FileDescriptor: fd,
	}
	if ipv6 {
		opts.Inet6Address = []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9876::1/126")}
		opts.DNSHijack = append(opts.DNSHijack, "[::]:53")
	}
	return opts
}

func coreInit(home string) (result error) {
	runLock.Lock()
	defer runLock.Unlock()
	if tunListener != nil {
		return errors.New("mihomoInit: cannot reinitialize a running TUN")
	}
	initialized = false

	if home == "" {
		return errors.New("mihomoInit: empty home dir")
	}
	if err := os.MkdirAll(home, 0o755); err != nil {
		return fmt.Errorf("mihomoInit: mkdir home: %w", err)
	}
	// The log relay survives coreStop. Switch its destination under the same lock
	// used by writeRedactedLogLine; no file descriptor is retained across writes.
	logFileMu.Lock()
	logRetryAfter = time.Time{}
	logSessionActive = true
	logNeedsMaintenance = true
	homeDir = home
	logFileMu.Unlock()
	// Soft-cap Go runtime memory with headroom for rules + gVisor while curbing VpnExtension SwapFull risk.
	debug.SetMemoryLimit(128 << 20)
	ensureCacheDbSafe(home)
	constant.SetHomeDir(home)
	log.SetLevel(log.WARNING)
	setOrdinaryLogLevel(log.WARNING)

	// 宿主只暴露受认证的安全重载和有限 PATCH，保留上游 embed 限制。
	route.SetEmbedMode(true)
	if err := initControllerSecurity(home); err != nil {
		return err
	}

	if logSub == nil { // 重复连接时幂等：只订阅一次，避免 relay goroutine 泄漏
		logSub = log.Subscribe() // 在 worker 线程首进 Go 后订阅，规避主线程 TLS 问题
		startLogRelay()
	}

	initialized = true
	log.Infoln("[OHOS] mihomo core initialized, home=%s", home)
	return nil
}

// startLogRelay - 把 mihomo 日志转发到 hilog（android_stub 的 __android_log_print
// 映射到 OH_LOG）并追加写入 homeDir/mihomo.log，供真机排障。落盘受两个约束：
//  1. logToFileEnabled=false（默认关，可在设置页开启）时只进 hilog、不写文件；
//  2. 超过 logFileMaxBytes 自动轮转为 mihomo.log.old，总量有界（≤2 份）。
func startLogRelay() {
	go func() {
		for e := range logSub {
			if !ordinaryLogEnabled(e.LogLevel) {
				continue
			}
			line := fmt.Sprintf("[%s] %s", e.LogLevel.String(), redactOrdinaryLog(e.Payload))
			hilogPrint(int(e.LogLevel), "mihomo", line)
			writeRedactedLogLine(line)
		}
	}()
}

func coreStartTun(fd int, configJson string, overridesJson string) (result error) {
	defer func() {
		if result != nil {
			invalidateControllerSession()
		}
	}()
	runLock.Lock()
	defer runLock.Unlock()

	if !initialized {
		return errors.New("mihomoStartTun: core not initialized, call mihomoInit first")
	}
	if tunListener != nil {
		return errors.New("mihomoStartTun: tun already running")
	}
	if fd <= 0 {
		return fmt.Errorf("mihomoStartTun: invalid tun fd %d", fd)
	}

	// 启动与 REST 热重载使用同一个最终约束与解析入口。
	cfg, status, err := preparePlatformConfigWithStatus(configJson, overridesJson)
	if err != nil {
		return err
	}
	ext := defaultTunExt()
	if err := startController(); err != nil {
		return err
	}
	executor.ApplyConfig(cfg, true)
	applyLogOverride(overridesJson)
	setOrdinaryLogLevel(cfg.General.LogLevel)
	activeOverrides = overridesJson
	if opts, err := parseManagedOptions(overridesJson); err == nil {
		status = finalizeManagedStatus(cfg, opts, status)
	}
	setManagedStatus(status)

	// 用系统 tun fd 起 gVisor 入站
	opts := defaultTunOptions(fd, cfg.General.IPv6)
	l, err := sing_tun.New(opts, tunnel.Tunnel)
	if err != nil {
		return fmt.Errorf("mihomoStartTun: start tun: %w", err)
	}
	tunListener = l
	enabled := cfg.General.IPv6
	tunIPv6Snapshot.Store(&enabled)
	activateControllerSession(configIdentity(configJson, overridesJson))
	log.Infoln("[OHOS] TUN started fd=%d stack=%s address=%s mtu=%d hijack=%v", fd, opts.Stack.String(), ext.address, ext.mtu, ext.dnsHijack)
	// Deterministically release temporary YAML/rule-set parsing spikes right after startup completes.
	runtime.GC()
	debug.FreeOSMemory()
	return nil
}

// applyOverrides - 把 ArkTS 设置页的用户设置（JSON）合并进 overlay。
// 合并顺序: profile overlay -> overrides -> 平台必需项，语义 = 用户覆写 > 订阅配置
// 同名键。键映射（ArkTS 驼峰 -> mihomo 配置 kebab）: mixedPort->mixed-port、
// logLevel->log-level、allowLan->allow-lan、mode->mode；IPv6 与系统 TUN 会话一致。logToFile 是 wrapper 专用开关（不属 mihomo 配置），单独消费。
// overridesJson 为空或解析失败时跳过该层（不影响启动）。
func applyOverrides(overlay map[string]any, overridesJson string) {
	// Neither a subscription nor REST reload can enable half a dual-stack tunnel.
	network := map[string]any{}
	_ = yaml.Unmarshal([]byte(overridesJson), &network)
	ipv6, _ := network["ipv6"].(bool)
	if snapshot := tunIPv6Snapshot.Load(); snapshot != nil {
		ipv6 = *snapshot
	}
	overlay["ipv6"] = ipv6
	if dns, ok := overlay["dns"].(map[string]any); ok {
		dns["ipv6"] = ipv6
	}

	// LAN exposure requires the host setting; subscription values are not consent.
	overlay["allow-lan"] = false
	if overridesJson == "" {
		log.Infoln("[OHOS] overrides: empty, skipped")
		return
	}
	ov := map[string]any{}
	if err := yaml.Unmarshal([]byte(overridesJson), &ov); err != nil {
		log.Warnln("[OHOS] overrides: invalid input, skipped")
		return
	}
	keyMap := map[string]string{
		"mixedPort": "mixed-port",
		"logLevel":  "log-level",
		"allowLan":  "allow-lan",
		"mode":      "mode",
	}
	for src, dst := range keyMap {
		v, ok := ov[src]
		if !ok {
			continue
		}
		if src == "allowLan" {
			if enabled, valid := v.(bool); valid {
				overlay[dst] = enabled
			}
			continue
		}
		// 用户未显式选择模式（空串）时跳过，保留订阅配置自带的 mode
		if dst == "mode" {
			if s, isStr := v.(string); !isStr || s == "" {
				continue
			}
		}
		overlay[dst] = v
	}
	log.Infoln("[OHOS] supported user overrides applied")
}

// Commit wrapper-only settings after configuration validation and application.
// Preparing a rejected candidate must not change the active logging policy.
func applyLogOverride(overridesJson string) {
	ov := map[string]any{}
	if yaml.Unmarshal([]byte(overridesJson), &ov) == nil {
		if enabled, ok := ov["logToFile"].(bool); ok {
			setLogToFile(enabled)
		}
	}
}

func coreStop() {
	runLock.Lock()
	defer runLock.Unlock()

	if tunListener != nil {
		_ = tunListener.Close()
		tunListener = nil
	}
	// 声明式 generic inbound 与固定顶层端口是不同的 listener 集合。
	listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
	listener.PatchTunnel(nil, tunnel.Tunnel)
	listener.ReCreateTuic(LC.TuicServer{}, tunnel.Tunnel)
	// 端口置 0 关闭固定顶层监听；Cleanup 本身只处理自动 TUN。
	listener.ReCreateMixed(0, tunnel.Tunnel)
	listener.ReCreateHTTP(0, tunnel.Tunnel)
	listener.ReCreateSocks(0, tunnel.Tunnel)
	listener.ReCreateRedir(0, tunnel.Tunnel)
	listener.ReCreateTProxy(0, tunnel.Tunnel)
	listener.ReCreateShadowSocks("", tunnel.Tunnel)
	listener.ReCreateVmess("", tunnel.Tunnel)
	MDNS.ReCreateServer("", nil, nil)
	stopController()
	activeOverrides = ""
	resetManagedStatus()
	tunIPv6Snapshot.Store(nil)
	log.Infoln("[OHOS] mihomo core stopped")
	// Quiesce only the ordinary file sink; the relay/hilog survive stop. Queued
	// events must not recreate files in an ended session.
	logFileMu.Lock()
	logSessionActive = false
	logFileMu.Unlock()
}
