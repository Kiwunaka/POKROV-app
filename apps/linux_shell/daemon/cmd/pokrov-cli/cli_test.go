//go:build linux

package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestDevicePairingUsesCanonicalSession(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var payload map[string]string
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
			t.Errorf("bad claim: %v", err)
		}
		if r.Method != "POST" || r.URL.Path != "/api/client/device-pairing/claim" ||
			payload["platform"] != "linux" || payload["code"] != "ABCD1234" || payload["install_id"] == "" {
			t.Error("unexpected claim request")
		}
		_, _ = io.WriteString(w, `{"ok":true,"canonical_account_id":"canonical","session":{"access_token":"example","refresh_token":"example","account_id":"legacy","canonical_account_id":"canonical"}}`)
	}))
	defer server.Close()
	session, err := (portal{base: server.URL, client: server.Client()}).claim(context.Background(), "ABCD1234", credentials{})
	if err != nil || !session.valid() || session.AccountID != "canonical" {
		t.Fatalf("claim result was rejected: %v", err)
	}
}

func TestManagedProfileUsesConfirmedProtectedOutbound(t *testing.T) {
	manifest := managedProfile{
		Format: "singbox-json",
		Config: json.RawMessage(`{
			"outbounds":[
				{"type":"selector","tag":"country","default":"node","outbounds":["node"]},
				{"type":"vless","tag":"node","server":"example.org"},
				{"type":"direct","tag":"unused"}
			],
			"route":{"final":"country"}
		}`),
	}
	manifest.SmartConnect.Selected = "de2"
	request, err := manifest.connection("de2", 2222)
	if err != nil {
		t.Fatal(err)
	}
	var config struct {
		Route struct {
			Final string `json:"final"`
		} `json:"route"`
		DNS struct {
			Servers []struct {
				Detour string `json:"detour"`
			} `json:"servers"`
		} `json:"dns"`
	}
	if json.Unmarshal([]byte(request.ConfigPayload), &config) != nil ||
		config.Route.Final != "node" || request.ResolvedNodeCode != "de2" || request.SSHPort != 2222 {
		t.Fatal("the confirmed node was not used")
	}
	if len(config.DNS.Servers) != 2 || config.DNS.Servers[0].Detour != "" || config.DNS.Servers[1].Detour != "node" {
		t.Fatal("the DNS bootstrap and tunneled resolver were not configured")
	}
	if _, err = manifest.connection("us2", 22); err == nil {
		t.Fatal("unconfirmed explicit server accepted")
	}
	manifest.Config = json.RawMessage(`{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`)
	if _, err = manifest.connection("", 22); err == nil {
		t.Fatal("unprotected final route accepted")
	}
}
