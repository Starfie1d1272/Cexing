package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	HTTP "net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"

	"github.com/metacubex/chi"
	MHTTP "github.com/metacubex/http"
	"github.com/metacubex/mihomo/component/ca"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/tunnel"
)

const panelProbeTimeout = 4 * time.Second

// Hold a slot until its tunnel worker actually exits, not just until the UI times out.
var panelProbeSlots = make(chan struct{}, 4)

var panelTargets = map[string]string{
	"latency/baidu":      "https://apps.bdimg.com/favicon.ico",
	"latency/cloudflare": "https://www.cloudflare.com/favicon.ico",
	"latency/github":     "https://github.githubassets.com/favicon.ico",
	"latency/youtube":    "https://yt3.ggpht.com/favicon.ico",
	"ip/ipip":            "https://myip.ipip.net/json",
	"ip/ipsb":            "https://api.ip.sb/geoip",
	"ip/ipwhois":         "https://ipwho.is/",
	"ip/ipapi":           "https://api.ipapi.is/",
}

func init() {
	route.Register(func(r chi.Router) {
		r.Get("/ohos/probes/{kind}/{service}", panelProbe)
	})
}

func panelProbe(w MHTTP.ResponseWriter, request *MHTTP.Request) {
	kind, id := chi.URLParam(request, "kind"), chi.URLParam(request, "service")
	target := panelTargets[kind+"/"+id]
	if target == "" || request.URL.RawQuery != "" || request.ContentLength != 0 {
		controllerError(w, 400, "invalid probe")
		return
	}
	if tunnel.Status() != tunnel.Running || !controllerSessionState().Active {
		controllerError(w, 503, "tunnel unavailable")
		return
	}
	ctx, cancel := context.WithTimeout(request.Context(), panelProbeTimeout)
	defer cancel()
	parsed, err := url.Parse(target)
	if err != nil {
		controllerError(w, 503, "probe unavailable")
		return
	}
	transport := &HTTP.Transport{
		DisableKeepAlives:      true,
		DisableCompression:     true,
		MaxResponseHeaderBytes: 16 * 1024,
		TLSClientConfig:        &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: ca.GetCertPool()},
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if network != "tcp" || addr != net.JoinHostPort(parsed.Hostname(), "443") {
				return nil, errors.New("invalid probe destination")
			}
			return dialPanelProbe(ctx, addr)
		},
	}
	defer transport.CloseIdleConnections()
	client := &HTTP.Client{Transport: transport, CheckRedirect: func(_ *HTTP.Request, _ []*HTTP.Request) error {
		return HTTP.ErrUseLastResponse
	}}
	out, err := HTTP.NewRequestWithContext(ctx, HTTP.MethodGet, target, nil)
	if err != nil {
		controllerError(w, 503, "probe unavailable")
		return
	}
	out.Header.Set("Cache-Control", "no-cache")
	start := time.Now()
	response, err := client.Do(out)
	if err != nil {
		if ctx.Err() != nil {
			controllerError(w, 504, "probe timeout")
		} else {
			controllerError(w, 503, "probe unavailable")
		}
		return
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		controllerError(w, 503, "probe unavailable")
		return
	}
	if kind == "latency" {
		// Measure time to valid HTTPS response headers; never download the image body.
		elapsed := max(1, time.Since(start).Round(time.Millisecond).Milliseconds())
		writeCityJSON(w, map[string]int64{"delay": elapsed})
		return
	}
	const maxBody = 8 * 1024
	body, err := io.ReadAll(io.LimitReader(response.Body, maxBody+1))
	if ctx.Err() != nil {
		controllerError(w, 504, "probe timeout")
		return
	}
	if err != nil || len(body) > maxBody {
		controllerError(w, 503, "probe unavailable")
		return
	}
	info, ok := parsePanelIP(id, body)
	if !ok {
		controllerError(w, 503, "probe unavailable")
		return
	}
	writeCityJSON(w, info)
}

func dialPanelProbe(ctx context.Context, addr string) (net.Conn, error) {
	metadata := &C.Metadata{NetWork: C.TCP, Type: C.INNER}
	if err := metadata.SetRemoteAddress(addr); err != nil {
		return nil, err
	}
	select {
	case panelProbeSlots <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	default:
		return nil, errors.New("probe busy")
	}
	local, ingress := net.Pipe()
	go func() {
		defer func() { <-panelProbeSlots }()
		tunnel.Tunnel.HandleTCPConn(ingress, metadata)
	}()
	return local, nil
}

type panelIPInfo struct {
	IP           string   `json:"ip"`
	Country      string   `json:"country"`
	Region       string   `json:"region"`
	City         string   `json:"city"`
	ASN          string   `json:"asn"`
	Organization string   `json:"organization"`
	Latitude     *float64 `json:"latitude"`
	Longitude    *float64 `json:"longitude"`
}

func parsePanelIP(service string, data []byte) (panelIPInfo, bool) {
	// No response headers, original error text or arbitrary JSON reaches the WebView.
	var wire struct {
		IP           string      `json:"ip"`
		Country      string      `json:"country"`
		Region       string      `json:"region"`
		City         string      `json:"city"`
		Latitude     *float64    `json:"latitude"`
		Longitude    *float64    `json:"longitude"`
		Ret          string      `json:"ret"`
		CC           string      `json:"cc"`
		ASNumber     json.Number `json:"asn_num"`
		ASNValue     json.Number `json:"asn"`
		ASOrg        string      `json:"asn_org"`
		ASOrgLong    string      `json:"asn_organization"`
		Organization string      `json:"organization"`
		Company      string      `json:"company_name"`
		Success      bool        `json:"success"`
		Lat          *float64    `json:"lat"`
		Lon          *float64    `json:"lon"`
		Data         struct {
			IP       string   `json:"ip"`
			Location []string `json:"location"`
		} `json:"data"`
		Connection struct {
			ASN json.Number `json:"asn"`
			Org string      `json:"org"`
		} `json:"connection"`
	}
	if err := json.Unmarshal(data, &wire); err != nil {
		return panelIPInfo{}, false
	}
	info := panelIPInfo{IP: wire.IP, Country: wire.Country, Region: wire.Region, City: wire.City,
		Latitude: wire.Latitude, Longitude: wire.Longitude, Organization: wire.Organization}
	switch service {
	case "ipip":
		if wire.Ret != "ok" {
			return panelIPInfo{}, false
		}
		info.IP = wire.Data.IP
		labels := append(wire.Data.Location, "", "", "")
		info.Country, info.Region, info.City = labels[0], labels[1], labels[2]
		if len(wire.Data.Location) > 3 {
			info.Organization = strings.Join(wire.Data.Location[3:], " ")
		}
	case "ipsb":
		info.ASN = string(wire.ASNValue)
		if info.Organization == "" {
			info.Organization = wire.ASOrgLong
		}
	case "ipwhois":
		if !wire.Success {
			return panelIPInfo{}, false
		}
		info.ASN, info.Organization = string(wire.Connection.ASN), wire.Connection.Org
	case "ipapi":
		info.Country, info.Latitude, info.Longitude = wire.CC, wire.Lat, wire.Lon
		info.ASN, info.Organization = string(wire.ASNumber), wire.ASOrg
		if info.Organization == "" {
			info.Organization = wire.Company
		}
	default:
		return panelIPInfo{}, false
	}
	ip, err := netip.ParseAddr(info.IP)
	if err != nil || ip.Zone() != "" {
		return panelIPInfo{}, false
	}
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() {
		return panelIPInfo{}, false
	}
	info.IP = ip.String()
	for _, value := range []string{info.Country, info.Region, info.City, info.Organization} {
		if len(value) > 256 || strings.ContainsAny(value, "\r\n\x00") {
			return panelIPInfo{}, false
		}
	}
	return info, true
}
