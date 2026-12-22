//go:build !ohos

package main

import (
	"github.com/metacubex/mihomo/constant"
)

// enforceStack - 非 ohos 平台不改写调用方传入的 TUN 栈
func enforceStack(stack constant.TUNStack) constant.TUNStack {
	return stack
}

// applyPlatformDefaults - 非 ohos 平台无额外默认值；最终平台投影统一设置
// Controller、监听范围与 DNS 监听。
func applyPlatformDefaults(overlay map[string]any) {}
