package main

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

func TestAllowedMMCDNURL(t *testing.T) {
	allowed, err := url.Parse("https://edge12-lax.live.mmcdn.com/v1/edge/streams/test/playlist.m3u8")
	if err != nil || !isAllowedMMCDNURL(allowed) {
		t.Fatal("expected MMCDN HTTPS URL to be allowed")
	}

	tests := []string{
		"http://edge12-lax.live.mmcdn.com/playlist.m3u8",
		"https://chaturbate.com/room/",
		"https://live.mmcdn.com.example.test/playlist.m3u8",
		"https://live.mmcdn.com@evil.test/playlist.m3u8",
	}
	for _, raw := range tests {
		parsed, _ := url.Parse(raw)
		if isAllowedMMCDNURL(parsed) {
			t.Fatalf("expected URL to be rejected: %s", raw)
		}
	}
}

func TestHandlerRejectsUnsupportedRequests(t *testing.T) {
	handler := newHandler(http.DefaultClient)

	request := httptest.NewRequest(http.MethodPost, "/fetch?url=https://edge.live.mmcdn.com/test.m3u8", nil)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for POST, got %d", response.Code)
	}

	request = httptest.NewRequest(http.MethodGet, "/fetch?url=https://chaturbate.com/test", nil)
	response = httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for non-CDN URL, got %d", response.Code)
	}
}
