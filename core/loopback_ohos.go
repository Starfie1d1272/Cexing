//go:build ohos

package main

import _ "unsafe" // go:linkname

// Disable mihomo's loopback detector on HarmonyOS:
//   - Outbound Go sockets are bound to the physical default network in socket_ohos.go.
//   - UDP detection enumerates local interfaces via netlink, which HarmonyOS SELinux
//     restricts for apps and would otherwise break UDP direct connections.
//
//go:linkname disableLoopBackDetector github.com/metacubex/mihomo/component/loopback.disableLoopBackDetector
var disableLoopBackDetector bool

func init() {
	disableLoopBackDetector = true
}
