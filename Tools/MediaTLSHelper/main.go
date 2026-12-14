package main

import (
	"context"
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	utls "github.com/refraction-networking/utls"
	"golang.org/x/net/http2"
)

const (
	chromeUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
		"AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
	originURL = "https://chaturbate.com"
)

func main() {
	transportName := flag.String("profile", "chrome", "TLS ClientHello profile")
	readyFile := flag.String("ready-file", "", "optional file to receive the loopback URL")
	flag.Parse()
	if *transportName != "chrome" {
		log.Fatalf("unsupported TLS profile %q", *transportName)
	}

	transport := newBrowserTransport()
	upstream := &http.Client{
		Transport: transport,
		Timeout:   30 * time.Second,
	}

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}

	server := &http.Server{
		Handler:      newHandler(upstream),
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 35 * time.Second,
		IdleTimeout:  60 * time.Second,
	}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-stop
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
	}()

	readyURL := fmt.Sprintf("http://%s", listener.Addr())
	fmt.Printf("READY %s\n", readyURL)
	if *readyFile != "" {
		if err := os.WriteFile(*readyFile, []byte(readyURL), 0o600); err != nil {
			_ = listener.Close()
			log.Fatalf("write ready file: %v", err)
		}
	}
	if err := server.Serve(listener); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}

func newBrowserTransport() *http2.Transport {
	return &http2.Transport{
		DialTLSContext: func(ctx context.Context, network, addr string, _ *tls.Config) (net.Conn, error) {
			dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
			raw, err := dialer.DialContext(ctx, network, addr)
			if err != nil {
				return nil, err
			}

			host, _, err := net.SplitHostPort(addr)
			if err != nil {
				_ = raw.Close()
				return nil, err
			}
			conn := utls.UClient(raw, &utls.Config{
				ServerName: host,
				MinVersion: utls.VersionTLS12,
				NextProtos: []string{"h2"},
			}, utls.HelloChrome_Auto)
			if err := conn.HandshakeContext(ctx); err != nil {
				_ = raw.Close()
				return nil, err
			}
			if conn.ConnectionState().NegotiatedProtocol != "h2" {
				_ = raw.Close()
				return nil, fmt.Errorf("server did not negotiate HTTP/2")
			}
			return conn, nil
		},
	}
}

func newHandler(upstream *http.Client) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/fetch" {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}

		target, err := url.Parse(r.URL.Query().Get("url"))
		if err != nil || !isAllowedMMCDNURL(target) {
			http.Error(w, "invalid media URL", http.StatusBadRequest)
			return
		}

		request, err := http.NewRequestWithContext(r.Context(), http.MethodGet, target.String(), nil)
		if err != nil {
			http.Error(w, "invalid media URL", http.StatusBadRequest)
			return
		}
		request.Header.Set("User-Agent", chromeUserAgent)
		request.Header.Set("Origin", originURL)
		request.Header.Set("Referer", originURL+"/")
		request.Header.Set("Accept", "application/vnd.apple.mpegurl, application/x-mpegURL, video/mp2t, video/mp4, */*")
		request.Header.Set("Cache-Control", "no-cache")
		request.Header.Set("Pragma", "no-cache")
		if byteRange := r.Header.Get("Range"); byteRange != "" {
			request.Header.Set("Range", byteRange)
		}

		response, err := upstream.Do(request)
		if err != nil {
			http.Error(w, "upstream request failed", http.StatusBadGateway)
			return
		}
		defer response.Body.Close()

		copyHeader(w.Header(), "Content-Type", response.Header)
		copyHeader(w.Header(), "Content-Length", response.Header)
		copyHeader(w.Header(), "Content-Range", response.Header)
		w.WriteHeader(response.StatusCode)
		_, _ = io.Copy(w, response.Body)
	})
}

func isAllowedMMCDNURL(target *url.URL) bool {
	host := strings.ToLower(target.Hostname())
	return target.Scheme == "https" &&
		(host == "live.mmcdn.com" || strings.HasSuffix(host, ".live.mmcdn.com"))
}

func copyHeader(destination http.Header, name string, source http.Header) {
	if value := source.Get(name); value != "" {
		destination.Set(name, value)
	}
}
