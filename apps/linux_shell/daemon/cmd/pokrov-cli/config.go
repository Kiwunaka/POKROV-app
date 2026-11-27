//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"strings"

	"github.com/Kiwunaka/pokrov-app/linux-daemon/internal/profile"
)

type managedOutbound struct {
	Type    string   `json:"type"`
	Tag     string   `json:"tag"`
	Detour  string   `json:"detour"`
	Default string   `json:"default"`
	Options []string `json:"outbounds"`
	raw     json.RawMessage
}

func (managed managedProfile) connection(node string, sshPort uint16) (profile.ConnectRequest, error) {
	const invalidProfile = "POKROV не выдал профиль, совместимый с этой версией CLI."
	var request profile.ConnectRequest
	if node != "" && !strings.EqualFold(managed.SmartConnect.Selected, node) {
		return request, errors.New("POKROV не подтвердил выбранный сервер. Обновите список командой sudo pokrov-cli servers.")
	}
	if managed.Format != "singbox-json" {
		return request, errors.New(invalidProfile)
	}
	var base struct {
		Outbounds []json.RawMessage `json:"outbounds"`
		Route     struct {
			Final string `json:"final"`
		} `json:"route"`
	}
	raw := managed.Config
	if len(raw) > 0 && raw[0] == '"' {
		var value string
		if json.Unmarshal(raw, &value) != nil {
			return request, errors.New(invalidProfile)
		}
		raw = []byte(value)
	}
	if json.Unmarshal(raw, &base) != nil {
		return request, errors.New(invalidProfile)
	}
	byTag := make(map[string]managedOutbound, len(base.Outbounds))
	for _, raw := range base.Outbounds {
		var outbound managedOutbound
		if json.Unmarshal(raw, &outbound) != nil || outbound.Tag == "" || byTag[outbound.Tag].Tag != "" {
			return request, errors.New(invalidProfile)
		}
		outbound.raw = raw
		byTag[outbound.Tag] = outbound
	}

	target := base.Route.Final
	visited := make(map[string]bool)
	for byTag[target].Type == "selector" {
		outbound := byTag[target]
		if visited[target] || len(outbound.Options) == 0 {
			return request, errors.New(invalidProfile)
		}
		visited[target] = true
		target = outbound.Default
		if target == "" {
			target = outbound.Options[0]
		}
	}

	// Keep the selected outbound and its dependencies. Legacy block, DNS and
	// other selectors from the subscription are not part of the CLI profile.
	var outbounds []json.RawMessage
	for tag := target; tag != ""; {
		current := byTag[tag]
		switch current.Type {
		case "vless", "hysteria2", "shadowsocks", "trojan", "tuic":
		default:
			return request, errors.New(invalidProfile)
		}
		if visited[tag] {
			return request, errors.New(invalidProfile)
		}
		visited[tag] = true
		outbounds = append(outbounds, current.raw)
		tag = current.Detour
	}
	if len(outbounds) == 0 {
		return request, errors.New(invalidProfile)
	}
	// Regular DNS uses the selected tunnel. Only VPN hostname resolution uses
	// the independent, encrypted bootstrap resolver.
	config, err := json.Marshal(map[string]any{
		"log": map[string]string{"level": "warn"},
		"inbounds": []map[string]any{{
			"type": "tun", "tag": "pokrov-tun",
			"address": []string{"172.19.0.1/28", "fdfe:dcba:9876::1/126"}, "mtu": 1400,
		}},
		"outbounds": outbounds,
		"dns": map[string]any{
			"servers": []map[string]any{
				{"type": "https", "tag": "dns-direct", "server": "1.1.1.1"},
				{"type": "https", "tag": "dns-vpn", "server": "1.1.1.1", "detour": target},
			},
			"final": "dns-vpn",
		},
		"route": map[string]any{
			"default_domain_resolver": map[string]string{"server": "dns-direct", "strategy": "ipv4_only"},
			"rules": []map[string]any{
				{"action": "sniff"},
				{"protocol": "bittorrent", "action": "reject"},
			},
			"final": target,
		},
	})
	if err != nil || len(config) > profile.MaximumConfigBytes {
		return request, errors.New(invalidProfile)
	}
	return profile.ConnectRequest{
		StageRequest: profile.StageRequest{
			ProfileName: "POKROV-CLI", ConfigPayload: string(config), RouteMode: "fullTunnel",
			ResolvedNodeCode: managed.SmartConnect.Selected, CoreEgressProbeRequired: true,
		},
		SSHPort: sshPort,
	}, nil
}
