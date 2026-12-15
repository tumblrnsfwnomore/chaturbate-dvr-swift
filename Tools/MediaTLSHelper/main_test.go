package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/quic-go/quic-go/http3"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

func TestMediaTransportDoesNotRetryHTTPRejections(t *testing.T) {
	for _, status := range []int{http.StatusForbidden, http.StatusTooManyRequests} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			transport := &mediaTransport{
				http3: roundTripFunc(func(*http.Request) (*http.Response, error) {
					return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(""))}, nil
				}),
				http2: roundTripFunc(func(*http.Request) (*http.Response, error) {
					t.Fatal("must not retry an HTTP rejection")
					return nil, nil
				}),
				unavailableUntil: make(map[string]time.Time),
			}
			request := httptest.NewRequest(http.MethodGet, "https://edge.live.mmcdn.com/test", nil)
			response, err := transport.RoundTrip(request)
			if err != nil || response.StatusCode != status {
				t.Fatalf("got response %v, error %v", response, err)
			}
			response.Body.Close()
		})
	}
}

func TestMediaTransportFallsBackOnlyOnConnectionFailure(t *testing.T) {
	h3Calls, h2Calls := 0, 0
	transport := &mediaTransport{
		http3: roundTripFunc(func(*http.Request) (*http.Response, error) {
			h3Calls++
			return nil, &http3UnavailableError{err: errors.New("connection unavailable")}
		}),
		http2: roundTripFunc(func(*http.Request) (*http.Response, error) {
			h2Calls++
			return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(""))}, nil
		}),
		unavailableUntil: make(map[string]time.Time),
	}
	request := httptest.NewRequest(http.MethodGet, "https://edge.live.mmcdn.com/test", nil)
	for range 2 {
		response, err := transport.RoundTrip(request)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
	}
	if h3Calls != 1 || h2Calls != 2 {
		t.Fatalf("expected one HTTP/3 attempt and two HTTP/2 requests, got %d and %d", h3Calls, h2Calls)
	}
}

func TestMediaTransportDoesNotRetryOtherErrorsOrCancellation(t *testing.T) {
	for _, test := range []struct {
		name   string
		err    error
		cancel bool
	}{
		{name: "request failure", err: errors.New("request failed after connection")},
		{name: "cancelled", err: &http3UnavailableError{err: context.Canceled}, cancel: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			transport := &mediaTransport{
				http3: roundTripFunc(func(*http.Request) (*http.Response, error) { return nil, test.err }),
				http2: roundTripFunc(func(*http.Request) (*http.Response, error) {
					t.Fatal("must not retry")
					return nil, nil
				}),
				unavailableUntil: make(map[string]time.Time),
			}
			request := httptest.NewRequest(http.MethodGet, "https://edge.live.mmcdn.com/test", nil)
			if test.cancel {
				ctx, cancel := context.WithCancel(request.Context())
				cancel()
				request = request.WithContext(ctx)
			}
			if _, err := transport.RoundTrip(request); err == nil {
				t.Fatal("expected an error")
			}
		})
	}
}

func TestHTTP3TransportConnectsAndReusesLocalServer(t *testing.T) {
	certServer := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer certServer.Close()
	roots := x509.NewCertPool()
	roots.AddCert(certServer.Certificate())
	packet, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer packet.Close()
	remoteAddrs := make(chan string, 2)
	server := &http3.Server{
		TLSConfig: certServer.TLS.Clone(),
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			remoteAddrs <- r.RemoteAddr
			w.Write([]byte(r.Proto))
		}),
	}
	go server.Serve(packet)
	defer server.Close()
	transport := newHTTP3Transport()
	transport.TLSClientConfig = &tls.Config{RootCAs: roots}
	defer transport.Close()
	client := &http.Client{Transport: transport, Timeout: 10 * time.Second}
	for range 2 {
		response, err := client.Get("https://" + packet.LocalAddr().String() + "/test")
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil || string(body) != "HTTP/3.0" {
			t.Fatalf("expected HTTP/3 response, got %q, error %v", body, err)
		}
	}
	if first, second := <-remoteAddrs, <-remoteAddrs; first != second {
		t.Fatal("expected a reused QUIC connection")
	}
}

func TestHandlerForwardsRetryAfter(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if got := r.Header.Get("X-Requested-With"); got != "XMLHttpRequest" {
			t.Errorf("expected media request header, got %q", got)
		}
		return &http.Response{
			StatusCode: http.StatusTooManyRequests,
			Header:     http.Header{"Retry-After": []string{"60"}},
			Body:       io.NopCloser(strings.NewReader("rate limited")),
		}, nil
	})}
	request := httptest.NewRequest(http.MethodGet, "/fetch?url=https://edge.live.mmcdn.com/test.m3u8", nil)
	response := httptest.NewRecorder()
	newHandler(client).ServeHTTP(response, request)
	if response.Code != http.StatusTooManyRequests || response.Header().Get("Retry-After") != "60" {
		t.Fatalf("expected 429 with Retry-After, got %d and %q", response.Code, response.Header().Get("Retry-After"))
	}
}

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

func TestParentProcessExitDetection(t *testing.T) {
	if parentProcessExited(1234, 1234) {
		t.Fatal("expected matching parent PID to remain alive")
	}
	if !parentProcessExited(1234, 1) {
		t.Fatal("expected reparented child to detect parent exit")
	}
	if !parentProcessExited(1234, 5678) {
		t.Fatal("expected changed parent PID to be treated as exit")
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
